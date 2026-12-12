#!/usr/bin/env bash
# The CT 130 agent-serving test (runs/2026-12-09-agent-serving.md), one part per call. Runs on
# the Proxmox host as root from the staged harness (../push-harness.sh), so the record can
# name the commit:
#
#   systemd-run --unit qwen4-test-outputs --collect -E HOME=/root \
#     /root/harness/<sha12>/pro-v620/qwen4/agent-serving-test.sh outputs
#
# Parts: outputs (part 1), fit (part 2), speed (part 3), q8 (part 4), spec (part 5); q8-speed
# runs part 4's speed alone, spec-speed part 5's. Each part refuses to start unless CT 130 holds both cards and no other guest runs
# (the speed parts allow the bench runner, CT 200), arms the thermal guard, and on exit stops the
# test servers, restores /etc/qwen4 and, unless the guard tripped, starts the servers that were
# enabled before. Raw data goes to /root/qwen4-runs/<RUN_ID>/.
set -Eeuo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly HERE
readonly VMID=130
readonly TEST_CARDS="0000:03:00.0 0000:83:00.0"
readonly SERVERS="split tensor gpu1 gpu2"
PART="${1:-}"
RUN_ID="${RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-${PART}}"
RUN_DIR="/root/qwen4-runs/${RUN_ID}"
REPS="${REPS:-3}"
# speed cells only: run just these, as "<config>:<rep>" words (CELLS="tensor4:3"), to finish a run
# that was cut short; reuse its RUN_ID so the summary covers every cell. A rerun keeps the run's
# copy of /etc/qwen4 and refuses to start until /etc/qwen4 matches it.
CELLS="${CELLS:-}"
# part 5's speed cells: these drafter arms ("mtp2 dflash2") besides the control; unset, each
# drafter's best timed length by one-stream decode.
SPEED_ARMS="${SPEED_ARMS:-}"
GUARD_LIMIT="${GUARD_LIMIT:-100}"
readonly BENCH_VMID=200
# Guests that may run besides CT 130: the speed stages' client.
case "${PART}" in
  speed | q8 | q8-speed | spec | spec-speed) ALLOWED_GUESTS="${BENCH_VMID}" ;;
  *) ALLOWED_GUESTS="" ;;
esac

usage() { echo "usage: agent-serving-test.sh <outputs|fit|speed|q8|q8-speed|spec|spec-speed>" >&2; exit 2; }
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "${RUN_DIR}/run.log"; }
die() { log "ERROR: $*"; exit 1; }
ct() { pct exec "${VMID}" -- "$@"; }
port_of() { ct bash -c ". /etc/qwen4/$1.env && echo \"\${PORT}\""; }
tripped() { [[ -e "${RUN_DIR}/THERMAL_TRIP" ]]; }
set_env() {  # <server> <key> <value>: one line of /etc/qwen4/<server>.env
  ct sed -i "s|^$2=.*|$2=$3|" "/etc/qwen4/$1.env"
}
# Both cards' junctions at or under COOL_C, or COOL_MAX_S seconds, so every cold fill starts alike.
cool_down() {
  local waited=0 hot pci h
  while ((waited < ${COOL_MAX_S:-300})); do
    hot=0
    for pci in ${TEST_CARDS}; do
      h="$(cat "/sys/bus/pci/devices/${pci}"/hwmon/hwmon*/temp2_input)"
      ((h / 1000 > ${COOL_C:-45})) && hot=1
    done
    ((hot == 0)) && return 0
    sleep 10
    waited=$((waited + 10))
  done
  log "cool-down: still above ${COOL_C:-45} °C after ${COOL_MAX_S:-300} s; going on"
}

preflight() {
  [[ $(id -u) -eq 0 ]] || die "run as root on the Proxmox host"
  [[ "$(pct status "${VMID}")" == "status: running" ]] || die "CT ${VMID} is not running"
  # ds41-host.sh is the only way cards move; its status names the holder of each card.
  local st
  st="$("${HERE}/../ds41/ds41-host.sh" status 2>&1)"
  for pci in ${TEST_CARDS}; do
    grep -qE "${pci} +held by CT ${VMID} " <<<"${st}" || die "CT ${VMID} does not hold ${pci}: run ds41-host.sh take ${VMID}"
  done
  local others
  others="$( { pct list | awk -v me="${VMID}" -v ok=" ${ALLOWED_GUESTS} " \
                 'NR > 1 && $2 == "running" && $1 != me && index(ok, " " $1 " ") == 0 {print "CT " $1}'
              qm list | awk 'NR > 1 && $3 == "running" {print "VM " $1}'; } | paste -sd' ' -)"
  [[ -z ${others} ]] || die "other guests are running (${others}); the record needs them off"
}

# The servers enabled at boot when the part started; restore() starts them again.
ENABLED_BEFORE=""
GUARD_PID=""
stop_all() {
  local s
  for s in ${SERVERS}; do ct systemctl stop "qwen4@${s}" 2>/dev/null || true; done
}
start_servers() {  # <server>...
  local s
  stop_all
  for s in "$@"; do ct systemctl start "qwen4@${s}"; done
  for s in "$@"; do
    if ! ct /usr/local/bin/qwen4-wait-health "${s}"; then
      ct journalctl -u "qwen4@${s}" --since "-15min" -o cat --no-pager >"${RUN_DIR}/journal-${s}-$(date -u +%H%M%S).log" 2>&1 || true
      return 1
    fi
  done
}
restore() {
  local rc=$?
  set +e
  [[ -n ${GUARD_PID} ]] && kill "${GUARD_PID}" 2>/dev/null
  stop_all
  if [[ -s "${RUN_DIR}/qwen4-env-before.tar" ]]; then
    ct bash -c 'rm -f /etc/qwen4/*.env && tar -xf - -C /etc/qwen4' <"${RUN_DIR}/qwen4-env-before.tar"
  fi
  if tripped; then
    log "thermal trip: servers left stopped; check cooling, then start them (qwen4-layout)"
  elif [[ -n ${ENABLED_BEFORE} ]]; then
    # shellcheck disable=SC2086
    start_servers ${ENABLED_BEFORE} && log "restored: ${ENABLED_BEFORE}"
  fi
  log "part ${PART} ended with status ${rc}"
}

begin() {
  mkdir -p "${RUN_DIR}"
  preflight
  local s
  for s in ${SERVERS}; do
    ct systemctl is-enabled --quiet "qwen4@${s}" 2>/dev/null && ENABLED_BEFORE+="${s} "
  done
  local saved="${RUN_DIR}/qwen4-env-before.tar"
  if [[ -s ${saved} ]]; then
    # A rerun into a run keeps its first copy: a cut run leaves /etc/qwen4 in a cell's state,
    # and copying that would make the exit restore it.
    # shellcheck disable=SC2016
    ct bash -c 'd="$(mktemp -d)"; tar -xf - -C "${d}" && diff -rq "${d}" /etc/qwen4 >/dev/null; rc=$?; rm -rf "${d}"; exit "${rc}"' <"${saved}" \
      || die "/etc/qwen4 differs from this run's copy; restore it first: pct exec ${VMID} -- bash -c 'rm -f /etc/qwen4/*.env && tar -xf - -C /etc/qwen4' <${saved}"
  else
    ct tar -cf - -C /etc/qwen4 . >"${saved}"
  fi
  trap restore EXIT
  if [[ -r "${HERE}/../../HARNESS_COMMIT" ]]; then cp "${HERE}/../../HARNESS_COMMIT" "${RUN_DIR}/"; fi
  # CT 130's passthrough names render nodes, not by-path links, so the guard watches both cards
  # by address and kills llama-server from the host; the record's runner stops on the trip file.
  CARDS="${TEST_CARDS}" LIMIT="${GUARD_LIMIT}" PATTERNS="llama-server" LOG="${RUN_DIR}/guard.log" \
    TRIP_FILE="${RUN_DIR}/THERMAL_TRIP" "${HERE}/../qwen38-flash-next/thermal-guard.sh" &
  GUARD_PID=$!
  sleep 3
  kill -0 "${GUARD_PID}" 2>/dev/null || die "thermal guard did not start; see ${RUN_DIR}/guard.log"
  log "part ${PART}: run ${RUN_ID}, enabled before: ${ENABLED_BEFORE:-none}"
}

# Greedy output probes, REPS interleaved reps, on "<name>:<servers>[:<slots>:<kv>]" configurations;
# without slots and KV a configuration runs as its env files stand.
probe_cells() {
  local ip rep entry cfg s slots kv
  local -a servers
  ip="$(ct hostname -I | awk '{print $1}')"
  for ((rep = 1; rep <= REPS; rep++)); do
    for entry in "$@"; do
      tripped && die "thermal trip"
      IFS=: read -r cfg s slots kv <<<"${entry}"
      IFS=, read -r -a servers <<<"${s}"
      if [[ -n ${slots} ]]; then
        for s in "${servers[@]}"; do
          set_env "${s}" PARALLEL "${slots}"
          set_env "${s}" KV_TYPE "${kv}"
        done
      fi
      log "rep ${rep} ${cfg}: starting ${servers[*]}${slots:+ with ${slots} slot(s) each, ${kv} KV}"
      if ! start_servers "${servers[@]}"; then
        log "rep ${rep} ${cfg}: a server did not become healthy (journal saved); skipped"
        continue
      fi
      if ((rep == 1)); then
        "${HERE}/../capture-env.sh" "${VMID}" "qwen4@${servers[0]}" >"${RUN_DIR}/env-${cfg}.json" 2>>"${RUN_DIR}/run.log" || true
      fi
      for s in "${servers[@]}"; do
        python3 "${HERE}/probe.py" --url "http://${ip}:$(port_of "${s}")" --config "${cfg}" \
          --server "${s}" --rep "${rep}" --out "${RUN_DIR}/probes.jsonl" 2>&1 | tee -a "${RUN_DIR}/run.log" \
          || log "rep ${rep} ${cfg}: probe.py failed on ${s}"
      done
    done
  done
  python3 "${HERE}/probe.py" --summarize "${RUN_DIR}/probes.jsonl" --reference ref-gpu1 \
    >"${RUN_DIR}/probes-summary.md"
  log "summary: ${RUN_DIR}/probes-summary.md"
}

# Part 1: greedy output probes on each configuration, f16 KV, as provisioned.
part_outputs() {
  probe_cells "ref-gpu1:gpu1" "ref-gpu2:gpu2" "pair:gpu1,gpu2" "split:split" "tensor:tensor"
}

# The fill text: the staged harness's scripts and docs, so the commit fixes it. Prints its path.
build_corpus() {
  local corpus="${RUN_DIR}/corpus.txt" f
  (cd "${HERE}/.." && find . -type f \( -name '*.sh' -o -name '*.py' -o -name '*.md' \) | LC_ALL=C sort |
    while read -r f; do printf '\n===== FILE: %s =====\n' "${f#./}"; cat "${f}"; done) >"${corpus}"
  log "corpus: $(wc -c <"${corpus}") bytes, sha256 $(sha256sum "${corpus}" | cut -c1-16)" >&2
  echo "${corpus}"
}

# Every slot filled to 128K cold, then the image probe, on "<name>:<servers>:<slots>[:<kv>]"
# configurations; residency, card and DIMM temperatures sampled throughout.
fit_cells() {  # <corpus> <configuration>...
  local corpus="$1" ip rep entry cfg slots kv s pci
  local -a servers urls samplers
  shift
  ip="$(ct hostname -I | awk '{print $1}')"
  for ((rep = 1; rep <= REPS; rep++)); do
    for entry in "$@"; do
      tripped && die "thermal trip"
      IFS=: read -r cfg s slots kv <<<"${entry}"
      IFS=, read -r -a servers <<<"${s}"
      for s in "${servers[@]}"; do
        set_env "${s}" PARALLEL "${slots}"
        if [[ -n ${kv} ]]; then set_env "${s}" KV_TYPE "${kv}"; fi
      done
      log "rep ${rep} ${cfg}: starting ${servers[*]} with ${slots} slot(s) each${kv:+, ${kv} KV}"
      if ! start_servers "${servers[@]}"; then
        log "rep ${rep} ${cfg}: a server did not become healthy (journal saved); skipped"
        continue
      fi
      if ((rep == 1)); then
        "${HERE}/../capture-env.sh" "${VMID}" "qwen4@${servers[0]}" >"${RUN_DIR}/env-${cfg}.json" 2>>"${RUN_DIR}/run.log" || true
      fi
      cool_down
      samplers=()
      for pci in ${TEST_CARDS}; do
        python3 "${HERE}/../qwen38-flash-next/vram-residency-sampler.py" --pci "${pci}" \
          --output "${RUN_DIR}/residency-${cfg}-r${rep}-${pci}.jsonl" &
        samplers+=($!)
      done
      python3 "${HERE}/fit.py" bmc --output "${RUN_DIR}/bmc-${cfg}-r${rep}.jsonl" &
      samplers+=($!)
      sleep 5
      urls=()
      for s in "${servers[@]}"; do urls+=(--url "http://${ip}:$(port_of "${s}")"); done
      python3 "${HERE}/fit.py" fill "${urls[@]}" --slots "${slots}" --corpus "${corpus}" --config "${cfg}" --rep "${rep}" \
        --out "${RUN_DIR}/fill.jsonl" 2>&1 | tee -a "${RUN_DIR}/run.log" \
        || log "rep ${rep} ${cfg}: a fill or the image probe failed"
      sleep 5
      kill "${samplers[@]}" 2>/dev/null || true
      wait "${samplers[@]}" 2>/dev/null || true
    done
  done
}

# Part 2: fit and heat, f16, on every layout at 4 and 8 slots.
part_fit() {
  local corpus
  corpus="$(build_corpus)"
  fit_cells "${corpus}" "pair:gpu1,gpu2:1" "split4:split:4" "split8:split:8" "tensor4:tensor:4" "tensor8:tensor:8"
  python3 "${HERE}/fit.py" summarize --run-dir "${RUN_DIR}" >"${RUN_DIR}/fit-summary.md"
  log "summary: ${RUN_DIR}/fit-summary.md"
}

# CT 200 ready for speed cells: running, with the cell script and the pinned corpus.
speed_prepare() {
  [[ "$(pct status "${BENCH_VMID}" 2>/dev/null)" == "status: running" ]] \
    || die "CT ${BENCH_VMID} (bench runner) is not running: build it with bench-runner/create-lxc-bench-runner.sh"
  pct push "${BENCH_VMID}" "${HERE}/speed-cell.sh" /usr/local/bin/qwen4-speed-cell --perms 755
  # Build the pinned corpus once, so concurrent clients do not race to build it.
  pct exec "${BENCH_VMID}" -- bash -c 'cd /opt/bench-runner/scripts/benchmarks &&
    python3 -c "import bench_common as b; b.corpus(\"code\"); b.corpus(\"docs\")"' \
    || die "CT ${BENCH_VMID} could not build the benchmark corpus"
  mkdir -p "${RUN_DIR}/results"
}

# The agent-session coding preset with one session per slot, then the concurrency sweep, from
# CT 200, thinking off, on "<name>:<servers>:<slots>:<sweep points>[:<kv>[:<llama-server flags>]]"
# configurations; residency sampled throughout.
speed_cells() {
  local ip rep entry cfg slots points kv extra s cell rc pci
  local -a servers targets ids samplers
  ip="$(ct hostname -I | awk '{print $1}')"
  for ((rep = 1; rep <= REPS; rep++)); do
    for entry in "$@"; do
      tripped && die "thermal trip"
      IFS=: read -r cfg s slots points kv extra <<<"${entry}"
      [[ -z ${CELLS} || " ${CELLS} " == *" ${cfg}:${rep} "* ]] || continue
      IFS=, read -r -a servers <<<"${s}"
      for s in "${servers[@]}"; do
        set_env "${s}" PARALLEL "${slots}"
        set_env "${s}" EXTRA_ARGS "\"--reasoning off${extra:+ ${extra}}\""
        if [[ -n ${kv} ]]; then set_env "${s}" KV_TYPE "${kv}"; fi
      done
      log "rep ${rep} ${cfg}: starting ${servers[*]} with ${slots} slot(s) each, thinking off${kv:+, ${kv} KV}${extra:+, ${extra}}"
      if ! start_servers "${servers[@]}"; then
        log "rep ${rep} ${cfg}: a server did not become healthy (journal saved); skipped"
        continue
      fi
      targets=()
      ids=()
      for s in "${servers[@]}"; do
        cell="${RUN_ID}-${cfg}-r${rep}"
        ((${#servers[@]} > 1)) && cell+="-${s}"
        ids+=("${cell}")
        targets+=("${cell}=http://${ip}:$(port_of "${s}")/v1")
        # The speed preset's reply caps assume no thinking.
        python3 - "http://${ip}:$(port_of "${s}")" <<'PY' || die "rep ${rep} ${cfg}: ${s} still thinks with --reasoning off"
import json, sys, urllib.request
body = {"messages": [{"role": "user", "content": "Say hello."}], "max_tokens": 64, "temperature": 0}
req = urllib.request.Request(sys.argv[1] + "/v1/chat/completions", json.dumps(body).encode(),
                             {"Content-Type": "application/json"})
msg = json.load(urllib.request.urlopen(req, timeout=120))["choices"][0]["message"]
sys.exit(1 if (msg.get("reasoning_content") or "").strip() else 0)
PY
      done
      if ((rep == 1)); then
        "${HERE}/../capture-env.sh" "${VMID}" "qwen4@${servers[0]}" >"${RUN_DIR}/env-${cfg}.json" 2>>"${RUN_DIR}/run.log" || true
      fi
      cool_down
      samplers=()
      for pci in ${TEST_CARDS}; do
        python3 "${HERE}/../qwen38-flash-next/vram-residency-sampler.py" --pci "${pci}" \
          --output "${RUN_DIR}/residency-speed-${cfg}-r${rep}-${pci}.jsonl" &
        samplers+=($!)
      done
      log "rep ${rep} ${cfg}: coding:${slots} on ${ids[*]}, then sweep ${points}"
      rc=0
      # env, not a prefix assignment: BENCH_VMID is read-only here.
      env GPU_VMID="${VMID}" BENCH_VMID="${BENCH_VMID}" REQUIRE_TARGET_TELEMETRY=true \
        "${HERE}/../../bench-runner/host/run-with-target-telemetry.sh" -- \
        pct exec "${BENCH_VMID}" -- /usr/local/bin/qwen4-speed-cell "${slots}" "${points}" "${targets[@]}" \
        >>"${RUN_DIR}/cells.log" 2>&1 || rc=$?
      ((rc == 0)) || log "rep ${rep} ${cfg}: the cell exited ${rc} (cells.log)"
      kill "${samplers[@]}" 2>/dev/null || true
      wait "${samplers[@]}" 2>/dev/null || true
      pct exec "${BENCH_VMID}" -- tar -C /results -cf - "${ids[@]}" | tar -xf - -C "${RUN_DIR}/results" \
        || log "rep ${rep} ${cfg}: could not copy ${ids[*]} from CT ${BENCH_VMID}"
    done
  done
  python3 "${HERE}/speed.py" --run-dir "${RUN_DIR}" --run-id "${RUN_ID}" >"${RUN_DIR}/speed-summary.md"
  log "summary: ${RUN_DIR}/speed-summary.md"
}

# Part 3: speed, f16, on the configurations that fit in part 2.
part_speed() {
  speed_prepare
  speed_cells "pair:gpu1,gpu2:1:1 2 4" "split4:split:4:1 2 4 8" "split8:split:8:1 2 4 8" "tensor4:tensor:4:1 2 4 8"
}

# Part 4: q8_0 KV on split, the layout part 3 ranked first. Probes against the one-card f16
# reference and split at f16; the fit at twice part 2's capacity (16 slots); then speed.
part_q8() {
  local corpus
  speed_prepare
  probe_cells "ref-gpu1:gpu1:1:f16" "split:split:8:f16" "splitq8:split:8:q8_0"
  corpus="$(build_corpus)"
  fit_cells "${corpus}" "split16q8:split:16:q8_0"
  q8_speed
}

# Part 4's speed: at 4 and 8 slots, and at 16 when every rep of the fit in RUN_DIR passed. Alone
# (part q8-speed, the run's RUN_ID) it finishes a part 4 whose fit was stopped early.
q8_speed() {
  local fit_rc=0
  local -a cells=("split4q8:split:4:1 2 4 8:q8_0" "split8q8:split:8:1 2 4 8:q8_0")
  python3 "${HERE}/fit.py" summarize --run-dir "${RUN_DIR}" --require split16q8 \
    >"${RUN_DIR}/fit-summary.md" || fit_rc=$?
  log "summary: ${RUN_DIR}/fit-summary.md"
  if ((fit_rc == 0)); then
    cells+=("split16q8:split:16:1 2 4 8 16:q8_0")
  else
    log "16 slots at q8_0 did not fit in every rep; speed at 4 and 8 slots only"
  fi
  speed_cells "${cells[@]}"
}

# Part 5: speculative decoding on the settled configuration, split at 8 slots with q8_0 KV.
# The drafters: the model's own MTP head, and the DFlash 2 drafter from the model repo.
readonly SPEC_SLOTS=8 SPEC_MAX=8
SPEC_CORPUS=""
SPEC_DRAFTER=""
SCAN_BEST=0
SCAN_LAST=0

# CT 200 ready, the pinned corpus built and the DFlash 2 drafter present.
spec_prepare() {
  local dir
  speed_prepare
  SPEC_CORPUS="$(build_corpus)"
  # The model's folder inside CT 130; MODEL_PATH expands there.
  # shellcheck disable=SC2016
  dir="$(ct bash -c '. /etc/qwen4/common.env && dirname "$(dirname "${MODEL_PATH}")"')"
  SPEC_DRAFTER="${dir}/MTP/dflash-Qwen4-35B-A3B-Q8_0.gguf"
  ct test -s "${SPEC_DRAFTER}" || die "no DFlash 2 drafter at ${SPEC_DRAFTER}: run create-lxc-qwen4.sh"
}

# An arm's llama-server flags: nospec, mtp<N> or dflash<N>, N the draft length.
spec_flags() {  # <arm>
  local n="${1##*[a-z]}"
  case "$1" in
    nospec) echo "" ;;
    mtp[1-9]*) echo "--spec-type draft-mtp --spec-draft-n-max ${n}" ;;
    dflash[1-9]*) echo "--spec-type draft-dflash2 -md ${SPEC_DRAFTER} -ctkd q8_0 -ctvd q8_0 --spec-draft-n-max ${n}" ;;
    *) return 1 ;;
  esac
}

# One arm: load split with these flags, sample residency, and at the time stage send the
# output probes; then spec.py's pass.
spec_arm() {  # <scan|time> <arm> <rep> [<llama-server flags>]
  local stage="$1" arm="$2" rep="$3" extra="${4:-}" url pci
  local -a samplers=()
  set_env split PARALLEL "${SPEC_SLOTS}"
  set_env split KV_TYPE q8_0
  set_env split EXTRA_ARGS "\"${extra}\""
  log "${stage} rep ${rep} ${arm}: starting split with ${SPEC_SLOTS} slots, q8_0 KV${extra:+, ${extra}}"
  if ! start_servers split; then
    log "${stage} rep ${rep} ${arm}: the server did not become healthy (journal saved)"
    return 1
  fi
  if [[ ${stage} == time ]] && ((rep == 1)); then
    "${HERE}/../capture-env.sh" "${VMID}" "qwen4@split" >"${RUN_DIR}/env-${arm}.json" 2>>"${RUN_DIR}/run.log" || true
  fi
  cool_down
  for pci in ${TEST_CARDS}; do
    python3 "${HERE}/../qwen38-flash-next/vram-residency-sampler.py" --pci "${pci}" \
      --output "${RUN_DIR}/residency-${stage}-${arm}-r${rep}-${pci}.jsonl" &
    samplers+=($!)
  done
  sleep 5
  url="http://$(ct hostname -I | awk '{print $1}'):$(port_of split)"
  if [[ ${stage} == time ]]; then
    python3 "${HERE}/probe.py" --url "${url}" --config "${arm}" --rep "${rep}" --out "${RUN_DIR}/probes.jsonl" \
      2>&1 | tee -a "${RUN_DIR}/run.log" || log "${stage} rep ${rep} ${arm}: the probes did not finish"
  fi
  python3 "${HERE}/spec.py" pass --url "${url}" --arm "${arm}" --stage "${stage}" --rep "${rep}" \
    --corpus "${SPEC_CORPUS}" --out "${RUN_DIR}/spec.jsonl" 2>&1 | tee -a "${RUN_DIR}/run.log" \
    || log "${stage} rep ${rep} ${arm}: a request failed"
  kill "${samplers[@]}" 2>/dev/null || true
  wait "${samplers[@]}" 2>/dev/null || true
}

# One drafter's draft length from 1, one rep each, until spec.py next says stop (two lengths
# in a row under 95% of the best score, or SPEC_MAX); sets SCAN_BEST, 0 when none ran, and
# SCAN_LAST, the longest length that ran.
spec_scan() {  # <prefix>
  local prefix="$1" n verdict
  SCAN_BEST=0
  SCAN_LAST=0
  for ((n = 1; n <= SPEC_MAX; n++)); do
    tripped && die "thermal trip"
    spec_arm scan "${prefix}${n}" 1 "$(spec_flags "${prefix}${n}")" || break
    SCAN_LAST=${n}
    verdict="$(python3 "${HERE}/spec.py" next --file "${RUN_DIR}/spec.jsonl" --prefix "${prefix}" --max "${SPEC_MAX}")"
    SCAN_BEST="${verdict#* }"
    [[ ${verdict%% *} == stop ]] && break
  done
  log "scan ${prefix}: best length ${SCAN_BEST}"
}

# 3. Speed at the slot count: the control and each drafter's arm (SPEED_ARMS, else each
# drafter's best timed length). Alone (part spec-speed, the run's RUN_ID) it reruns this stage.
spec_speed() {
  local prefix arm flags
  local -a arms=() cells=("nospec:split:${SPEC_SLOTS}:1 2 4 8:q8_0")
  if [[ -n ${SPEED_ARMS} ]]; then
    read -r -a arms <<<"${SPEED_ARMS}"
  else
    for prefix in mtp dflash; do
      arm="$(python3 "${HERE}/spec.py" best --file "${RUN_DIR}/spec.jsonl" --prefix "${prefix}")"
      if [[ -n ${arm} ]]; then arms+=("${arm}"); fi
    done
  fi
  for arm in "${arms[@]}"; do
    flags="$(spec_flags "${arm}")" || die "unknown arm ${arm}: nospec, mtp<N> or dflash<N>"
    cells+=("${arm}:split:${SPEC_SLOTS}:1 2 4 8:q8_0:${flags}")
  done
  log "speed: ${cells[*]%%:*}"
  speed_cells "${cells[@]}"
  python3 "${HERE}/spec.py" summarize --run-dir "${RUN_DIR}" >"${RUN_DIR}/spec-summary.md"
}

part_spec() {
  local rep i k arm prefix n
  local -a arms=(nospec)
  spec_prepare
  # 1. The scans, one rep each: the control, then each drafter.
  spec_arm scan nospec 1 || die "the control did not start"
  for prefix in mtp dflash; do
    spec_scan "${prefix}"
    for n in $((SCAN_BEST - 1)) "${SCAN_BEST}" $((SCAN_BEST + 1)); do
      if ((SCAN_BEST > 0 && n >= 1 && n <= SCAN_LAST)); then arms+=("${prefix}${n}"); fi
    done
  done
  python3 "${HERE}/spec.py" summarize --run-dir "${RUN_DIR}" >"${RUN_DIR}/spec-summary.md"
  # 2. Timing: the control and each drafter's best length and its neighbours, REPS interleaved
  # reps, the order rotated by one each rep.
  log "timing: ${arms[*]}"
  k=${#arms[@]}
  for ((rep = 1; rep <= REPS; rep++)); do
    for ((i = 0; i < k; i++)); do
      tripped && die "thermal trip"
      arm="${arms[(i + rep - 1) % k]}"
      spec_arm time "${arm}" "${rep}" "$(spec_flags "${arm}")" || true
    done
  done
  python3 "${HERE}/spec.py" summarize --run-dir "${RUN_DIR}" >"${RUN_DIR}/spec-summary.md"
  python3 "${HERE}/probe.py" --summarize "${RUN_DIR}/probes.jsonl" --reference nospec >"${RUN_DIR}/probes-summary.md"
  log "summaries: ${RUN_DIR}/spec-summary.md, ${RUN_DIR}/probes-summary.md"
  spec_speed
}

case "${PART}" in
  outputs) begin; part_outputs ;;
  fit) begin; part_fit ;;
  speed) begin; part_speed ;;
  q8) begin; part_q8 ;;
  q8-speed)
    [[ -s "${RUN_DIR}/fill.jsonl" ]] || { echo "no fit in ${RUN_DIR}: pass the part 4 run's RUN_ID" >&2; exit 1; }
    begin; speed_prepare; q8_speed ;;
  spec) begin; part_spec ;;
  spec-speed)
    [[ -s "${RUN_DIR}/spec.jsonl" ]] || { echo "no part 5 in ${RUN_DIR}: pass its RUN_ID" >&2; exit 1; }
    begin; spec_prepare; spec_speed ;;
  *) usage ;;
esac
