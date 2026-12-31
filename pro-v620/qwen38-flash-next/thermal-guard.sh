#!/usr/bin/env bash
# Safety net for a HAND-DRIVEN benchmark on the EPYC platform. Runs on the host.
#
# The production gpu-thermal-watchdog stops the container's model *service*; a
# llama-server or llama-bench started by hand is not that service, so the watchdog
# cannot stop it and the 105C hardware MODE1 reset becomes the only backstop.
set -Eeuo pipefail

LIMIT="${LIMIT:-100}"
POLL="${POLL:-2}"
LOG="${LOG:-/root/qwen38-flash-next/guard.log}"
# What to kill. Defaults cover a hand-started server and llama-bench, not the managed
# unit (leave that to the production watchdog).
PATTERNS="${PATTERNS:-llama-bench llama-server}"
# VMID=<ct> guards only that container's cards and acts only inside it, so a sweep in
# one container cannot take down another's production server. Unset, it watches both
# cards (or CARDS) and acts in the running container that mounts the hot card by its by-path
# name, else on the host, where it reaches the processes of every container. The undervolt
# harnesses and ../qwen4/agent-serving-test.sh run it that way.
VMID="${VMID:-}"
# A container's cards: an address in a by-path mount, or a render node as ds41-host.sh passes it.
# A node without a PCI device keeps its own name, which the hwmon check below refuses.
ct_cards() {
  local conf node
  conf="$(pct config "$1")" || return 1
  {
    grep -oE 'pci-0000:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]' <<<"$conf" | sed 's/^pci-//' || true
    for node in $(grep -oE '/dev/dri/renderD[0-9]+' <<<"$conf"); do
      basename "$(readlink -e "/sys/class/drm/${node##*/}/device" || echo "$node")"
    done
  } | sort -u
}
if [ -n "$VMID" ]; then
  CARDS="$(ct_cards "$VMID" | paste -sd' ' -)"
  [ -n "$CARDS" ] || { echo "FATAL: CT ${VMID} has no passed-through card" >&2; exit 1; }
fi
CARDS="${CARDS:-0000:03:00.0 0000:83:00.0}"
# placement-sweep.sh refuses to start a cell while this file exists, and does not restart
# the server on exit. Remove it once cooling is checked.
TRIP_FILE="${TRIP_FILE:-/root/qwen38-flash-next/THERMAL_TRIP}"
# The model unit a sweep drives in the guarded container (placement-sweep.sh's UNIT), stopped
# on a trip after the PATTERNS processes. No default: empty stops no unit.
UNIT="${UNIT:-}"

mkdir -p "$(dirname "$LOG")"

# The running container whose config binds this card, if any.
owner_of() {
  local ct
  for ct in $(pct list | awk 'NR > 1 && $2 == "running" {print $1}'); do
    if pct config "$ct" | grep -q "pci-${1}-render"; then printf '%s' "$ct"; return 0; fi
  done
  return 1
}

hwmon_for() {
  local pci="$1" h
  for h in "/sys/bus/pci/devices/${pci}/hwmon/"hwmon*; do
    [ -d "$h" ] && { printf '%s' "$h"; return 0; }
  done
  return 1
}

# Fail CLOSED on a missing sensor: if the guard cannot read a card it must say so and
# exit, not poll forever believing everything is cool.
for pci in $CARDS; do
  hwmon_for "$pci" >/dev/null || { echo "FATAL: no hwmon for ${pci} — refusing to run blind" >&2; exit 1; }
done
echo "$(date -u +%FT%TZ) guard armed: cards=[${CARDS}] limit=${LIMIT}C patterns=[${PATTERNS}] unit=${UNIT:-none}" | tee -a "$LOG"

while :; do
  for pci in $CARDS; do
    # This guard exists because the systemd watchdog cannot protect a hand-driven benchmark,
    # so anything it cannot SEE must shed load rather than be assumed cold.
    # ⚠️ Validate each reading SEPARATELY. Testing `${jr}${mr}` lets one empty reading beside
    # one numeric reading concatenate to a numeric string and pass, after which the empty one
    # becomes 0 °C and never trips. A missing hwmon directory routes the same way — the
    # startup check only proves it existed at startup.
    unreadable=""
    if ! h="$(hwmon_for "$pci")"; then
      unreadable="hwmon directory gone"
    else
      jr="$(cat "${h}/temp2_input" 2>/dev/null || true)"
      mr="$(cat "${h}/temp3_input" 2>/dev/null || true)"
      case "$jr" in ""|*[!0-9]*) unreadable="junction='${jr}'" ;; esac
      case "$mr" in ""|*[!0-9]*) unreadable="${unreadable:+${unreadable} }mem='${mr}'" ;; esac
    fi
    if [ -n "$unreadable" ]; then
      echo "$(date -u +%FT%TZ) 🔴 ${pci}: UNREADABLE (${unreadable}) — treating as OVER-TEMP" | tee -a "$LOG"
      j=999; m=999
    else
      j=$(( jr / 1000 )); m=$(( mr / 1000 ))
    fi
    hot=$(( j > m ? j : m ))
    if [ "$hot" -ge "$LIMIT" ]; then
      echo "$(date -u +%FT%TZ) THERMAL GUARD: ${pci} junction=${j}C mem=${m}C >= ${LIMIT}C — killing [${PATTERNS}]" \
        | tee -a "$LOG"
      echo "$(date -u +%FT%TZ) ${pci} junction=${j}C mem=${m}C" >>"$TRIP_FILE"
      ct="${VMID:-$(owner_of "$pci" || true)}"
      if [ -n "$ct" ]; then
        for p in $PATTERNS; do pct exec "$ct" -- pkill -f "$p" || true; done
        # A sweep drives this unit; stopping it ends the cell.
        if [ -n "$UNIT" ]; then pct exec "$ct" -- systemctl stop "$UNIT" 2>/dev/null || true; fi
      else
        # No container owns the card: the load was started on the host.
        for p in $PATTERNS; do pkill -f "$p" || true; done
      fi
    fi
  done
  sleep "$POLL"
done
