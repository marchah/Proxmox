#!/usr/bin/env bash
# DeepSeek decode on CT 125 while other cores load the host: does the engine's CPU lane slow down when memory is
# loaded, and is it the memory or the CPU's clock?
#
# The engine copies the experts its CPU lane computes into RAM and reads them there every token. If decode holds its
# speed while another process reads memory at full rate, the lane is not limited by memory bandwidth or loaded latency,
# and moving its memory closer (NPS4, NUMA placement) cannot make it faster.
#
# One engine start, then blocks of the same greedy requests (maya_ab.py from strata-v620, staged in CT 125), each
# block with one of these on HOG_CPUS, in ORDER:
#   off       nothing
#   mem (on)  membench-readbw.c with a 4 GB array and 200 passes a run, back to back: memory reads at full rate
#   cpu       cpuspin.c: AVX2 FMAs on registers, no memory traffic: the same CPUs busy, the package's power up
# Every block starts with the hottest DIMM at or below COOL_C; a block during which a DIMM reaches CAP_C is marked
# capped (at 66 °C the BMC cuts memory bandwidth to a third). Every 2 s, clocks.tsv records the package's power (RAPL)
# and, for the lane's CPUs and the hog's, the share of time busy and the clock while busy (APERF/MPERF against the
# 2.4 GHz base). With the engine stopped, calibration windows measure the host idle and each hog alone.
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
LANE_CPUS="${LANE_CPUS:-8-31}"
HOG_DOUBLES=500000000
HOG_PASSES=200
HOG_RAMP_S=5
CAL_IDLE_S=10
CAL_MEM_S=30
CAL_CPU_S=15
COOL_C="${COOL_C:-58}"
CAP_C="${CAP_C:-66}"
COOL_TIMEOUT_S=1200
READY_TIMEOUT_S=1800
SAMPLE_S=5
CLOCK_S=2
BASE_MHZ=2400
D=/models-dev/211-upstream-spike
PROMPTS=${D}/prompts/maya-ab-v1.json
CLIENT=${D}/bin/maya_ab.py
CFG=/home/agent/strata-serve/deepseek41.json
TAG="${TAG:-memload-$(date +%F-%H%M)}"
OUT="${OUT:-/root/membench/${TAG}}"
CT_OUT="${D}/runs/${TAG}"
SAMPLER_PID=""
CLOCK_PID=""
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

# clocks.tsv: epoch, package W, then for the lane's CPUs and the hog's: busy share and MHz while busy.
start_clocks() {
  python3 -I - "${OUT}/clocks.tsv" "${LANE_CPUS}" "${HOG_CPUS}" "${CLOCK_S}" "${BASE_MHZ}" <<'EOF' &
import os, struct, sys, time

out, lane, hog, step, base = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4]), float(sys.argv[5])
def cpus(spec):
    r = []
    for part in spec.split(","):
        a, _, b = part.partition("-")
        r += list(range(int(a), int(b or a) + 1))
    return r
lane, hog = cpus(lane), cpus(hog)
fds = {c: os.open(f"/dev/cpu/{c}/msr", os.O_RDONLY) for c in set(lane + hog)}
def msr(c, r):
    return struct.unpack("<Q", os.pread(fds[c], 8, r))[0]
rapl = "/sys/class/powercap/intel-rapl:0/"
wrap = int(open(rapl + "max_energy_range_uj").read())
def snap():
    return time.time(), int(open(rapl + "energy_uj").read()), {c: (msr(c, 0xE8), msr(c, 0xE7)) for c in fds}
def group(prev, cur, dt, cs):
    da = sum(cur[c][0] - prev[c][0] for c in cs)
    dm = sum(cur[c][1] - prev[c][1] for c in cs)
    return dm / (dt * base * 1e6 * len(cs)), (base * da / dm if dm else 0.0)
with open(out, "w") as f:
    f.write("epoch\tpkg_w\tlane_busy\tlane_mhz\thog_busy\thog_mhz\n")
    t0, e0, s0 = snap()
    while True:
        time.sleep(step)
        t1, e1, s1 = snap()
        dt = t1 - t0
        de = e1 - e0 if e1 >= e0 else e1 + wrap - e0
        lb, lm = group(s0, s1, dt, lane)
        hb, hm = group(s0, s1, dt, hog)
        f.write(f"{t1:.3f}\t{de / dt / 1e6:.1f}\t{lb:.3f}\t{lm:.0f}\t{hb:.3f}\t{hm:.0f}\n")
        f.flush()
        t0, e0, s0 = t1, e1, s1
EOF
  CLOCK_PID=$!
}

stop_bg() {
  local p
  for p in "${SAMPLER_PID}" "${CLOCK_PID}"; do
    [[ -n ${p} ]] || continue
    kill "${p}" 2>/dev/null || true
    wait "${p}" 2>/dev/null || true
  done
  SAMPLER_PID="" CLOCK_PID=""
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

# A hog on HOG_CPUS. mem: back-to-back readbw runs, one hog.tsv row a run (start, end, label, best MB/s, average pass
# time in s); cpu: one cpuspin process until stopped.
hog_start() {
  local label="$1" kind="$2"
  if [[ ${kind} == cpu ]]; then
    OMP_NUM_THREADS="${HOG_THREADS}" OMP_PROC_BIND=spread OMP_PLACES=threads \
      taskset -c "${HOG_CPUS}" "${OUT}/bin/cpuspin" &
    HOG_PID=$!
    return
  fi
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
  pkill -f "^${OUT}/bin/(hog|cpuspin)$" 2>/dev/null || true
  HOG_PID=""
}

cleanup() { hog_stop; stop_bg; }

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
  [[ -r /dev/cpu/0/msr && -r /sys/class/powercap/intel-rapl:0/energy_uj ]] || die "no MSR or RAPL access (modprobe msr)"
  for arm in ${ORDER}; do [[ ${arm} =~ ^(off|on|mem|cpu)$ ]] || die "ORDER: ${arm} is not off, mem (on) or cpu"; done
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
    echo "hogs: ${HOG_THREADS} threads on ${HOG_CPUS}; mem ${HOG_DOUBLES} doubles ($(( HOG_DOUBLES * 8 / 1000000000 )) GB), ${HOG_PASSES} passes a run; lane CPUs ${LANE_CPUS}"
    echo "ct${CT}:"
    pct config "${CT}" | grep -E '^(cores|memory|lxc.cgroup2.cpuset.cpus|dev[0-9]+):' | sed 's/^/  /'
    echo "engine: $(in_ct "${exe}" --version 2>&1 | head -1)"
    echo "guests:"
    pct list | awk 'NR > 1 {print "  " $1 " " $2 " " $3}'
    echo "checksums:"
    in_ct sha256sum "${exe}" "${CFG}" "${PROMPTS}" "${CLIENT}" | sed 's/^/  /'
    (cd "${OUT}" && sha256sum bin/hog bin/cpuspin "${HERE}/membench-readbw.c" "${HERE}/cpuspin.c") | sed 's/^/  /'
  } > "${OUT}/env.txt"
}

build_hogs() {
  gcc -O3 -march=native -fopenmp -mcmodel=medium -DNTIMES="${HOG_PASSES}" -DREAD_ARRAY_SIZE="${HOG_DOUBLES}L" \
    -o "${OUT}/bin/hog" "${HERE}/membench-readbw.c"
  gcc -O2 -march=native -fopenmp -o "${OUT}/bin/cpuspin" "${HERE}/cpuspin.c"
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

# A calibration window with the engine stopped. calib.tsv: label, start, end.
calibrate() {
  local label="$1" kind="$2" secs="$3" t0
  [[ ${kind} == none ]] || hog_start calibration "${kind}"
  t0="$(date +%s.%N)"
  sleep "${secs}"
  printf '%s\t%s\t%s\n' "${label}" "${t0}" "$(date +%s.%N)" >> "${OUT}/calib.tsv"
  hog_stop
}

# One block: the plan's requests with the arm's hog. blocks.tsv, no header: block, arm (off, on, mem, cpu or warmup),
# start, end, hottest DIMM at the start. The summary leaves the warm-up out.
run_block() {
  local n="$1" arm="$2" cool t0 t1
  cool="$(wait_cool)"
  case ${arm} in
    on|mem) hog_start "block-${n}" mem; sleep "${HOG_RAMP_S}" ;;
    cpu) hog_start "block-${n}" cpu; sleep "${HOG_RAMP_S}" ;;
  esac
  log "block ${n}: ${arm}, hottest DIMM ${cool} C"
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

def tsv(name, header=False):
    f = out / name
    if not f.exists():
        return []
    rows = [l.split("\t") for l in f.read_text().split("\n") if l]
    return rows[1:] if header else rows

every = tsv("blocks.tsv")
blocks = [b for b in every if b[1] != "warmup"]
arms = list(dict.fromkeys(b[1] for b in blocks))
hog, sens, clocks, calib = tsv("hog.tsv"), tsv("sensors.tsv", True), tsv("clocks.tsv", True), tsv("calib.tsv")

def results(n):
    return [json.loads(l) for l in (out / "client" / f"block-{n}" / "results.jsonl").read_text().split("\n") if l]

def med(v):
    v = [x for x in v if x is not None]
    return st.median(v) if v else None

def mean(v):
    v = [x for x in v if x is not None]
    return sum(v) / len(v) if v else None

def fmt(x, d=2):
    return "-" if x is None else f"{x:.{d}f}"

def window(t0, t1):
    """Mean package W, lane busy share and MHz, hog busy share and MHz over the clock samples inside [t0, t1]."""
    s = [[float(x) for x in r] for r in clocks if t0 + 1 <= float(r[0]) <= t1]
    return [mean([r[i] for r in s]) for i in range(1, 6)] if s else [None] * 5

# The engine's lines for this start, in order and without timestamps. A request is one engine call, or two when the
# server closes the thinking at its cap and calls again for the answer: that call reuses at least the first one's
# prompt (sometimes its thinking too) and extends it. The first request is the readiness check's single token.
srv, prev = [], None
for line in (out / "engine.log").read_text().split("\n"):
    m = re.search(r"maya ds4 serve: prompt (\d+) tokens = (\d+) reused .*?\b(\d+) generated in (\d+) ms"
                  r".*?CPU lane ([\d.]+)%", line)
    if not m:
        continue
    p, r, g, ms, lane = int(m[1]), int(m[2]), int(m[3]), int(m[4]), float(m[5])
    if prev and r > 0 and r >= prev[0] and p >= prev[0] + prev[1]:
        srv[-1] = {k: srv[-1][k] + v for k, v in (("gen", g), ("ms", ms), ("lane_w", lane * g), ("calls", 1))}
    else:
        srv.append({"gen": g, "ms": ms, "lane_w": lane * g, "calls": 1})
    prev = (p, g)
if srv and srv[0]["gen"] == 1:
    srv = srv[1:]
order = [(b[0], i) for b in every for i in range(len(results(b[0])))]
aligned = len(srv) == len(order)
server = dict(zip(order, srv)) if aligned else {}

rows, notes, outputs, bw = [], [], {}, {}
if not aligned:
    notes.append(f"{len(srv)} engine requests for {len(order)} client requests (another client, or a missing line): "
                 "no server figures")
for n, arm, t0, t1, cool in blocks:
    t0, t1 = float(t0), float(t1)
    peak = max((int(v) for r in sens if t0 - 5 <= float(r[0]) <= t1 + 5 for v in r[2:] if v != "NA"), default=None)
    capped = peak is not None and peak >= cap
    hr = med([doubles * 8 / float(h[4]) / 1e9 for h in hog if h[2] == f"block-{n}"])
    w = window(t0, t1)
    bw[n] = (arm, w, hr, capped)
    for i, r in enumerate(results(n)):
        sv = server.get((n, i))
        key = (r["generated_tokens"], hashlib.sha256(r["answer"].encode()).hexdigest()[:12], r["reasoning_chars"])
        outputs.setdefault(r["name"], {}).setdefault(key, []).append(n)
        rows.append({"block": n, "arm": arm, "name": r["name"], "gen": r["generated_tokens"], "client": r["decode_tps"],
                     "server": sv["gen"] / (sv["ms"] / 1000) if sv and sv["ms"] else None,
                     "lane": sv["lane_w"] / sv["gen"] if sv and sv["gen"] else None,
                     "peak": peak, "capped": capped, "hog": hr, "check": r["check"]})

lines = ["# Decode with and without a hog on other cores", "",
         f"Blocks: {len(blocks)}; capped blocks (a DIMM at {cap} C or more) are left out of the medians.", "",
         "| Block | Arm | Request | Generated | Server decode t/s | Client decode t/s | CPU lane % | Peak DIMM C |",
         "| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: |"]
for r in rows:
    lines.append(f"| {r['block']} | {r['arm']} | {r['name']} | {r['gen']} | {fmt(r['server'])} | {fmt(r['client'])} | "
                 f"{fmt(r['lane'], 1)} | {r['peak']}{' capped' if r['capped'] else ''} |")
if clocks:
    lines += ["", "Per block (means over the 2 s samples):", "",
              "| Block | Arm | Package W | Lane CPUs busy | Lane MHz while busy | Hog CPUs busy | Hog MHz while busy | Hog GB/s |",
              "| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for n, (arm, w, hr, capped) in bw.items():
        lines.append(f"| {n} | {arm} | {fmt(w[0], 1)} | {fmt(w[1], 3)} | {fmt(w[2], 0)} | {fmt(w[3], 3)} | {fmt(w[4], 0)} | "
                     f"{fmt(hr, 1)} |")
base = "off" if "off" in arms else arms[0]
lines += ["", f"Medians over uncapped blocks, against `{base}`:", "",
          "| Request | Arm | Server t/s | Against off | Client t/s | CPU lane % |", "| --- | --- | ---: | ---: | ---: | ---: |"]
for name in names:
    def pick(arm, k):
        return med([r[k] for r in rows if r["name"] == name and r["arm"] == arm and not r["capped"]])
    ref = pick(base, "server")
    for arm in arms:
        v = pick(arm, "server")
        d = f"{100 * (v / ref - 1):+.1f}%" if v and ref and arm != base else "-"
        lines.append(f"| {name} | {arm} | {fmt(v)} | {d} | {fmt(pick(arm, 'client'))} | {fmt(pick(arm, 'lane'), 1)} |")
if clocks:
    lines += ["", "Clocks and power by arm (medians of the block means):", "",
              "| Arm | Package W | Lane CPUs busy | Lane MHz while busy | Hog CPUs busy | Hog MHz while busy | Hog GB/s |",
              "| --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for arm in arms:
        ws = [(w, hr) for a, w, hr, c in bw.values() if a == arm and not c]
        col = [med([w[i] for w, _ in ws]) for i in range(5)]
        lines.append(f"| {arm} | {fmt(col[0], 1)} | {fmt(col[1], 3)} | {fmt(col[2], 0)} | {fmt(col[3], 3)} | "
                     f"{fmt(col[4], 0)} | {fmt(med([hr for _, hr in ws]), 1)} |")
    if calib:
        lines += ["", "Calibration, engine stopped:", "",
                  "| Window | Package W | Hog CPUs busy | Hog MHz while busy | Hog GB/s |", "| --- | ---: | ---: | ---: | ---: |"]
        for label, t0, t1 in calib:
            w = window(float(t0), float(t1))
            hr = med([doubles * 8 / float(h[4]) / 1e9 for h in hog
                      if h[2] == "calibration" and float(t0) <= float(h[0]) and float(h[1]) <= float(t1) + 1]) \
                if label == "mem" else None
            lines.append(f"| {label} | {fmt(w[0], 1)} | {fmt(w[3], 3)} | {fmt(w[4], 0)} | {fmt(hr, 1)} |")
else:
    cal = [doubles * 8 / float(h[4]) / 1e9 for h in hog if h[2] == "calibration"]
    lines += ["", f"Hog alone (engine stopped): {fmt(med(cal), 1)} GB/s median over {len(cal)} runs; during the "
              f"hog blocks: {fmt(med([r['hog'] for r in rows if r['hog'] is not None]), 1)} GB/s."]
lines += ["", "Outputs: " + "; ".join(f"{k}: {len(v)} distinct over {sum(len(b) for b in v.values())} answers"
                                       for k, v in outputs.items()), ""]
lines += [f"- {x}" for x in notes] or [f"- the engine's log holds one request for each of the client's {len(order)}, "
                                       "warm-up included: no other client"]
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
  log "building the hogs into ${OUT}"
  build_hogs
  capture_env "${commit}"
  start_sampler
  start_clocks

  log "stopping ${UNIT} for the calibration"
  in_ct systemctl stop "${UNIT}"
  wait_cool > /dev/null
  calibrate idle none "${CAL_IDLE_S}"
  calibrate mem mem "${CAL_MEM_S}"
  calibrate cpu cpu "${CAL_CPU_S}"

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
  stop_bg

  in_ct journalctl -u "${UNIT}" --since "@${svc_start}" -o short-unix --no-pager > "${OUT}/journal.txt"
  # The engine writes its per-request lines to its own log, not the journal: this start's part of it.
  in_ct tail -n "+$(( log_before + 1 ))" "${engine_log}" > "${OUT}/engine.log"
  in_ct tar -C "${CT_OUT}" -cf - . | tar -C "${OUT}/client" -xf -
  summarize "${OUT}"
  log "done: ${OUT}; ${UNIT} keeps serving"
}

main "$@"
