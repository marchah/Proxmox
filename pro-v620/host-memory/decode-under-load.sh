#!/usr/bin/env bash
# DeepSeek decode on CT 125 with and without a memory-bandwidth hog on cores the container does not use: does the
# engine's CPU lane slow down when memory is loaded?
#
# The engine copies the experts its CPU lane computes into RAM and reads them there every token. If decode holds its
# speed while another process reads memory at full rate, the lane is not limited by memory bandwidth or loaded latency,
# and moving its memory closer (NPS4, NUMA placement) cannot make it faster.
#
# One engine start, then blocks of the same greedy requests (maya_ab.py from strata-v620, staged in CT 125) with the
# hog off or on in ORDER (ABBA by default). The hog is membench-readbw.c built with a 4 GB array and 200 passes, run
# back to back on HOG_CPUS. Every block starts with the hottest DIMM at or below COOL_C; a block during which a DIMM
# reaches CAP_C is marked capped (at 66 °C the BMC cuts memory bandwidth to a third).
#
# Runs on the Proxmox HOST as root, from a harness staged by ../push-harness.sh, with every guest but CT 125 shut down
# (../TEST-RECORDS.md). CT 125 must hold GPU 2. SUMMARIZE=<out dir> rewrites a finished run's summary.md only.
set -Eeuo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
CT="${CT:-125}"
UNIT=strata-deepseek
GPU2=0000:83:00.0
ORDER="${ORDER:-off on on off off on on off}"
PLAN="${PLAN:-prose,code}"
HOG_CPUS="${HOG_CPUS:-0-7,32-39}"
HOG_THREADS="${HOG_THREADS:-16}"
HOG_DOUBLES=500000000
HOG_PASSES=200
HOG_RAMP_S=5
CALIBRATE_S=30
COOL_C="${COOL_C:-58}"
CAP_C="${CAP_C:-66}"
COOL_TIMEOUT_S=1200
READY_TIMEOUT_S=1800
SAMPLE_S=5
D=/models-dev/211-upstream-spike
PROMPTS=${D}/prompts/maya-ab-v1.json
CLIENT=${D}/bin/maya_ab.py
CFG=/home/agent/strata-serve/deepseek41.json
TAG="${TAG:-memload-$(date +%F-%H%M)}"
OUT="${OUT:-/root/membench/${TAG}}"
CT_OUT="${D}/runs/${TAG}"
SAMPLER_PID=""
HOG_PID=""
MODEL=""

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "[$(date +%T)] $*"; }

harness_commit() {
  local d="${HERE}"
  while [[ ${d} != / ]]; do
    if [[ -f ${d}/HARNESS_COMMIT ]]; then head -1 "${d}/HARNESS_COMMIT"; return; fi
    d="$(dirname "${d}")"
  done
}

in_ct() { pct exec "${CT}" -- "$@"; }
as_agent() { pct exec "${CT}" -- su - agent -c "$1"; }

# One line: CPU temperature, then DIMMs A-H, in °C ("NA" when the BMC gives no reading).
read_temps() {
  ipmitool sdr type temperature 2>/dev/null | awk -F'|' '
    {name = $1; gsub(/ /, "", name); v = $5; gsub(/[^0-9]/, "", v)}
    name == "CPUTemp" {cpu = v}
    name ~ /DDR4[A-H]$/ {d[substr(name, length(name))] = v}
    END {
      printf "%s", (cpu == "" ? "NA" : cpu)
      n = split("A B C D E F G H", L, " ")
      for (i = 1; i <= n; i++) printf "\t%s", (d[L[i]] == "" ? "NA" : d[L[i]])
      printf "\n"
    }'
}

hottest_dimm() {
  read_temps | awk -F'\t' '{for (i = 2; i <= 9; i++) if ($i != "NA" && $i + 0 > m) m = $i + 0} END {if (m) print m}'
}

start_sampler() {
  printf 'epoch\tCPU\tDDR4A\tDDR4B\tDDR4C\tDDR4D\tDDR4E\tDDR4F\tDDR4G\tDDR4H\n' > "${OUT}/sensors.tsv"
  ( while :; do printf '%s\t%s\n' "$(date +%s)" "$(read_temps)" >> "${OUT}/sensors.tsv"; sleep "${SAMPLE_S}"; done ) &
  SAMPLER_PID=$!
}

stop_sampler() {
  [[ -n ${SAMPLER_PID} ]] || return 0
  kill "${SAMPLER_PID}" 2>/dev/null || true
  wait "${SAMPLER_PID}" 2>/dev/null || true
  SAMPLER_PID=""
}

wait_cool() {
  local t0=${SECONDS} m
  while :; do
    m="$(hottest_dimm)"
    [[ -n ${m} ]] || die "no DIMM temperature from the BMC"
    if (( m <= COOL_C )); then echo "${m}"; return; fi
    (( SECONDS - t0 < COOL_TIMEOUT_S )) || die "hottest DIMM still ${m} C after ${COOL_TIMEOUT_S} s"
    sleep 15
  done
}

# The hog: back-to-back runs, one hog.tsv row a run (start, end, label, best MB/s, average pass time in s).
hog_start() {
  local label="$1"
  (
    while :; do
      s="$(date +%s.%N)"
      r="$(OMP_NUM_THREADS="${HOG_THREADS}" OMP_PROC_BIND=spread OMP_PLACES=threads \
            taskset -c "${HOG_CPUS}" "${OUT}/bin/hog" | awk '/^Read:/ {print $2 "\t" $3}')"
      [[ -n ${r} ]] && printf '%s\t%s\t%s\t%s\n' "${s}" "$(date +%s.%N)" "${label}" "${r}" >> "${OUT}/hog.tsv"
    done
  ) &
  HOG_PID=$!
}

hog_stop() {
  [[ -n ${HOG_PID} ]] || return 0
  kill "${HOG_PID}" 2>/dev/null || true
  wait "${HOG_PID}" 2>/dev/null || true
  pkill -f "^${OUT}/bin/hog$" 2>/dev/null || true
  HOG_PID=""
}

cleanup() { hog_stop; stop_sampler; }

preflight() {
  local others render
  [[ ${EUID} -eq 0 ]] || die "run as root on the Proxmox host"
  others="$( { pct list | awk -v ct="${CT}" 'NR > 1 && $2 == "running" && $1 != ct {print "CT " $1}'
              qm list | awk 'NR > 1 && $3 == "running" {print "VM " $1}'; } | paste -sd' ')"
  [[ -z ${others} ]] || die "guests running besides CT ${CT} (${others}); shut them down first"
  [[ $(pct status "${CT}") == "status: running" ]] || die "CT ${CT} is not running"
  render="$(basename "$(readlink -f "/dev/dri/by-path/pci-${GPU2}-render")")"
  pct config "${CT}" | grep -qE "^dev[0-9]+: /dev/dri/${render}(,|$)" || die "CT ${CT} does not hold GPU 2 (${render})"
  awk '/^MemAvailable:/ {exit !($2 > 16 * 1024 * 1024)}' /proc/meminfo || die "less than 16 GiB of memory available"
  in_ct test -f "${PROMPTS}" -a -f "${CLIENT}" || die "CT ${CT} lacks ${PROMPTS} or ${CLIENT}"
  [[ ! -e ${OUT} ]] || die "${OUT} already exists"
  in_ct test ! -e "${CT_OUT}" || die "${CT_OUT} already exists in CT ${CT}"
}

capture_env() {
  local commit="$1" exe
  exe="$(in_ct python3 -c "import json; print(json.load(open('${CFG}'))['exe'])")"
  {
    echo "date: $(date -Iseconds)"
    echo "harness: ${commit}"
    echo "kernel: $(uname -r)"
    echo "bios: $(cat /sys/class/dmi/id/bios_version) $(cat /sys/class/dmi/id/bios_date)"
    echo "cpu: $(awk -F': ' '/^model name/ {print $2; exit}' /proc/cpuinfo)"
    echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
    echo "numa_nodes: $(find /sys/devices/system/node -maxdepth 1 -name 'node[0-9]*' | wc -l)"
    echo "thp: $(cat /sys/kernel/mm/transparent_hugepage/enabled)"
    echo "gcc: $(gcc --version | head -1)"
    echo "order: ${ORDER}; plan: ${PLAN}; cool ${COOL_C} C; cap ${CAP_C} C"
    echo "hog: ${HOG_THREADS} threads on ${HOG_CPUS}, ${HOG_DOUBLES} doubles ($(( HOG_DOUBLES * 8 / 1000000000 )) GB), ${HOG_PASSES} passes a run"
    echo "ct${CT}:"
    pct config "${CT}" | grep -E '^(cores|memory|lxc.cgroup2.cpuset.cpus|dev[0-9]+):' | sed 's/^/  /'
    echo "engine: $(in_ct "${exe}" --version 2>&1 | head -1)"
    echo "guests:"
    pct list | awk 'NR > 1 {print "  " $1 " " $2 " " $3}'
    echo "checksums:"
    in_ct sha256sum "${exe}" "${CFG}" "${PROMPTS}" "${CLIENT}" | sed 's/^/  /'
    (cd "${OUT}" && sha256sum bin/hog "${HERE}/membench-readbw.c") | sed 's/^/  /'
  } > "${OUT}/env.txt"
}

build_hog() {
  gcc -O3 -march=native -fopenmp -mcmodel=medium -DNTIMES="${HOG_PASSES}" -DREAD_ARRAY_SIZE="${HOG_DOUBLES}L" \
    -o "${OUT}/bin/hog" "${HERE}/membench-readbw.c"
}

# Ready: the API lists the model and answers a one-token request.
wait_ready() {
  local t0=${SECONDS}
  while :; do
    MODEL="$(in_ct curl -sf -m 10 http://127.0.0.1:1234/v1/models 2>/dev/null \
               | python3 -c 'import json, sys; print(json.load(sys.stdin)["data"][0]["id"])' 2>/dev/null || true)"
    if [[ -n ${MODEL} ]] && in_ct curl -sf -m 600 http://127.0.0.1:1234/v1/chat/completions \
         -H 'Content-Type: application/json' \
         -d "{\"model\":\"${MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"Say OK.\"}],\"max_tokens\":1,\"temperature\":0}" \
         > /dev/null 2>&1; then
      return 0
    fi
    (( SECONDS - t0 < READY_TIMEOUT_S )) || die "${UNIT} not ready after ${READY_TIMEOUT_S} s"
    sleep 5
  done
}

# One block: the plan's requests, the hog off or on. blocks.tsv, no header: block, arm (off, on or warmup), start, end,
# hottest DIMM at the start. The summary leaves the warm-up out.
run_block() {
  local n="$1" arm="$2" cool t0 t1
  cool="$(wait_cool)"
  if [[ ${arm} == on ]]; then hog_start "block-${n}"; sleep "${HOG_RAMP_S}"; fi
  log "block ${n}: hog ${arm}, hottest DIMM ${cool} C"
  t0="$(date +%s.%N)"
  as_agent "python3 ${CLIENT} run ${PROMPTS} ${CT_OUT}/block-${n} --plan ${PLAN} --model ${MODEL}" >> "${OUT}/client.log" 2>&1 \
    || { hog_stop; die "the client failed in block ${n} (client.log)"; }
  t1="$(date +%s.%N)"
  hog_stop
  printf '%s\t%s\t%s\t%s\t%s\n' "${n}" "${arm}" "${t0}" "${t1}" "${cool}" >> "${OUT}/blocks.tsv"
}

summarize() {
  python3 -I - "$1" "${CAP_C}" "${PLAN}" "${HOG_DOUBLES}" <<'EOF'
import hashlib, json, re, statistics as st, sys
from pathlib import Path

out, cap, plan, doubles = Path(sys.argv[1]), int(sys.argv[2]), sys.argv[3].split(","), int(sys.argv[4])
names = [n for p in plan for n in ([f"conv-{i}" for i in range(1, 6)] if p == "conv" else [p])]
every = [l.split("\t") for l in (out / "blocks.tsv").read_text().split("\n") if l]
blocks = [b for b in every if b[1] != "warmup"]
hog = [l.split("\t") for l in (out / "hog.tsv").read_text().split("\n") if l] if (out / "hog.tsv").exists() else []
sens = [l.split("\t") for l in (out / "sensors.tsv").read_text().split("\n")[1:] if l]

def results(n):
    return [json.loads(l) for l in (out / "client" / f"block-{n}" / "results.jsonl").read_text().split("\n") if l]

# The engine's lines for this start, in order and without timestamps. A request is one engine call, or two when the
# server closes the thinking at its cap and calls again for the answer: that call reuses the first one's prompt
# whole. The first request is the readiness check's single token.
srv, prev = [], None
for line in (out / "engine.log").read_text().split("\n"):
    m = re.search(r"maya ds4 serve: prompt (\d+) tokens = (\d+) reused .*?\b(\d+) generated in (\d+) ms"
                  r".*?CPU lane ([\d.]+)%", line)
    if not m:
        continue
    p, r, g, ms, lane = int(m[1]), int(m[2]), int(m[3]), int(m[4]), float(m[5])
    if prev and r == prev[0] and p >= prev[0] + prev[1]:
        srv[-1] = {k: srv[-1][k] + v for k, v in (("gen", g), ("ms", ms), ("lane_w", lane * g), ("calls", 1))}
    else:
        srv.append({"gen": g, "ms": ms, "lane_w": lane * g, "calls": 1})
    prev = (p, g)
if srv and srv[0]["gen"] == 1:
    srv = srv[1:]
order = [(b[0], i) for b in every for i in range(len(results(b[0])))]
aligned = len(srv) == len(order)
server = dict(zip(order, srv)) if aligned else {}

def med(v):
    v = [x for x in v if x is not None]
    return st.median(v) if v else None

def fmt(x, d=2):
    return "-" if x is None else f"{x:.{d}f}"

rows, notes, outputs = [], [], {}
if not aligned:
    notes.append(f"{len(srv)} engine requests for {len(order)} client requests (another client, or a missing line): "
                 "no server figures")
for n, arm, t0, t1, cool in blocks:
    t0, t1 = float(t0), float(t1)
    peak = max((int(v) for r in sens if t0 - 5 <= float(r[0]) <= t1 + 5 for v in r[2:] if v != "NA"), default=None)
    capped = peak is not None and peak >= cap
    hr = [doubles * 8 / float(h[4]) / 1e9 for h in hog if h[2] == f"block-{n}"]
    for i, r in enumerate(results(n)):
        sv = server.get((n, i))
        key = (r["generated_tokens"], hashlib.sha256(r["answer"].encode()).hexdigest()[:12], r["reasoning_chars"])
        outputs.setdefault(r["name"], {}).setdefault(key, []).append(n)
        rows.append({"block": n, "arm": arm, "name": r["name"], "gen": r["generated_tokens"], "client": r["decode_tps"],
                     "server": sv["gen"] / (sv["ms"] / 1000) if sv and sv["ms"] else None,
                     "lane": sv["lane_w"] / sv["gen"] if sv and sv["gen"] else None,
                     "calls": sv["calls"] if sv else None,
                     "peak": peak, "capped": capped, "hog": med(hr), "check": r["check"]})

lines = ["# Decode with and without the memory hog", "",
         f"Blocks: {len(blocks)}; capped blocks (a DIMM at {cap} C or more) are left out of the medians.", "",
         "| Block | Hog | Request | Generated | Server decode t/s | Client decode t/s | CPU lane % | Hog GB/s | Peak DIMM C |",
         "| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
for r in rows:
    lines.append(f"| {r['block']} | {r['arm']} | {r['name']} | {r['gen']} | {fmt(r['server'])} | {fmt(r['client'])} | "
                 f"{fmt(r['lane'], 1)} | {fmt(r['hog'], 1)} | {r['peak']}{' capped' if r['capped'] else ''} |")
lines += ["", "Medians over uncapped blocks:", "",
          "| Request | Server, hog off | Server, hog on | On against off | Client, hog off | Client, hog on | CPU lane % off / on |",
          "| --- | ---: | ---: | ---: | ---: | ---: | --- |"]
for name in names:
    def pick(arm, k):
        return med([r[k] for r in rows if r["name"] == name and r["arm"] == arm and not r["capped"]])
    off, on = pick("off", "server"), pick("on", "server")
    d = f"{100 * (on / off - 1):+.1f}%" if off and on else "-"
    lines.append(f"| {name} | {fmt(off)} | {fmt(on)} | {d} | {fmt(pick('off', 'client'))} | {fmt(pick('on', 'client'))} | "
                 f"{fmt(pick('off', 'lane'), 1)} / {fmt(pick('on', 'lane'), 1)} |")
cal = [doubles * 8 / float(h[4]) / 1e9 for h in hog if h[2] == "calibration"]
lines += ["", f"Hog alone (engine stopped): {fmt(med(cal), 1)} GB/s median over {len(cal)} runs; "
          f"during the hog-on blocks: {fmt(med([r['hog'] for r in rows if r['arm'] == 'on']), 1)} GB/s.", "",
          "Outputs: " + "; ".join(f"{k}: {len(v)} distinct over {sum(len(b) for b in v.values())} answers"
                                  for k, v in outputs.items()), ""]
lines += [f"- {x}" for x in notes] or [f"- the engine's log holds one request for each of the client's {len(order)}, "
                                       "warm-up included: no other client"]
lines.append("- checks: " + ", ".join(f"{r['name']} {r['check']}" for r in rows if r["check"] is not None) if any(
    r["check"] is not None for r in rows) else "- checks: none in this plan")
(out / "summary.md").write_text("\n".join(lines) + "\n")
print("\n".join(lines))
EOF
}

main() {
  local commit svc_start n=0 arm engine_log log_before
  if [[ -n ${SUMMARIZE:-} ]]; then summarize "${SUMMARIZE}"; return; fi
  commit="$(harness_commit)"
  [[ -n ${commit} ]] || die "no HARNESS_COMMIT: stage with ../push-harness.sh"
  preflight
  mkdir -p "${OUT}/bin" "${OUT}/client"
  trap cleanup EXIT
  log "building the hog into ${OUT}"
  build_hog
  capture_env "${commit}"
  start_sampler

  log "stopping ${UNIT} for the hog's calibration"
  in_ct systemctl stop "${UNIT}"
  wait_cool > /dev/null
  hog_start calibration
  sleep "${CALIBRATE_S}"
  hog_stop

  engine_log="$(in_ct python3 -c "import json; print(json.load(open('${CFG}'))['log'])")"
  log_before="$(in_ct bash -c "wc -l < ${engine_log}")"
  svc_start="$(date +%s)"
  log "starting ${UNIT}"
  in_ct systemctl start "${UNIT}"
  wait_ready
  log "ready after $(( $(date +%s) - svc_start )) s, model ${MODEL}"
  as_agent "mkdir -p ${CT_OUT}"
  run_block 0 warmup
  for arm in ${ORDER}; do
    n=$(( n + 1 ))
    run_block "${n}" "${arm}"
  done
  stop_sampler

  in_ct journalctl -u "${UNIT}" --since "@${svc_start}" -o short-unix --no-pager > "${OUT}/journal.txt"
  # The engine writes its per-request lines to its own log, not the journal: this start's part of it.
  in_ct tail -n "+$(( log_before + 1 ))" "${engine_log}" > "${OUT}/engine.log"
  in_ct tar -C "${CT_OUT}" -cf - . | tar -C "${OUT}/client" -xf -
  summarize "${OUT}"
  log "done: ${OUT}; ${UNIT} keeps serving"
}

main "$@"
