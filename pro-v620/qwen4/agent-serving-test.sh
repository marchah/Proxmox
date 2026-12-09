#!/usr/bin/env bash
# The CT 130 agent-serving test (runs/2026-12-09-agent-serving.md), one part per call. Runs on
# the Proxmox host as root from the staged harness (../push-harness.sh), so the record can
# name the commit:
#
#   systemd-run --unit qwen4-test-outputs --collect -E HOME=/root \
#     /root/harness/<sha12>/pro-v620/qwen4/agent-serving-test.sh outputs
#
# Parts: outputs (part 1). Each part refuses to start unless CT 130 holds both cards and no
# other guest runs, arms the thermal guard, and on exit, trip or not, stops the test servers,
# restores /etc/qwen4 and starts the servers that were enabled before. Raw data goes to
# /root/qwen4-runs/<RUN_ID>/.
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
GUARD_LIMIT="${GUARD_LIMIT:-100}"

usage() { echo "usage: agent-serving-test.sh <outputs>" >&2; exit 2; }
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "${RUN_DIR}/run.log"; }
die() { log "ERROR: $*"; exit 1; }
ct() { pct exec "${VMID}" -- "$@"; }
port_of() { ct bash -c ". /etc/qwen4/$1.env && echo \"\${PORT}\""; }
tripped() { [[ -e "${RUN_DIR}/THERMAL_TRIP" ]]; }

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
  others="$( { pct list | awk -v me="${VMID}" 'NR > 1 && $2 == "running" && $1 != me {print "CT " $1}'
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
  ct tar -cf - -C /etc/qwen4 . >"${RUN_DIR}/qwen4-env-before.tar"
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

# Part 1: greedy output probes on each configuration, f16 KV, as provisioned.
part_outputs() {
  local ip rep cfg servers s
  ip="$(ct hostname -I | awk '{print $1}')"
  local -a configs=("ref-gpu1:gpu1" "ref-gpu2:gpu2" "pair:gpu1,gpu2" "split:split" "tensor:tensor")
  for ((rep = 1; rep <= REPS; rep++)); do
    for entry in "${configs[@]}"; do
      tripped && die "thermal trip"
      cfg="${entry%%:*}"
      IFS=, read -r -a servers <<<"${entry#*:}"
      log "rep ${rep} ${cfg}: starting ${servers[*]}"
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

case "${PART}" in
  outputs) begin; part_outputs ;;
  *) usage ;;
esac
