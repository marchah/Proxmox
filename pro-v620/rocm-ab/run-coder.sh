#!/usr/bin/env bash
# A dense coder on GPU 2 (0000:83:00.0), Vulkan vs ROCm, in VM 301. Proxmox HOST, root.
#
# Qwen3.8-27B UD-Q4_K_XL with q8_0 KV and reasoning off, per backend: no speculation, its own
# DFlash2 drafter at draft length 8 (the former on-box coder's setting), and its own MTP head
# at draft length 2 (the coder before that; longer MTP drafts measured worse). ONLY picks arms. Each arm serves one session of agent-sim.py: a coding-agent conversation that
# grows to ~126k tokens through 4k-token file reads and periodic code-writing turns, with
# the prompt cache on, so prefill and decode are measured at every depth an agent passes.
# Arms rotate every repetition so drift spreads evenly.
#
# When it finishes or fails, the card returns to the host and CT's model service (CT_SERVICE)
# is re-enabled. `systemctl stop` on the unit kills that restore along with the run; follow it
# with card.sh restore. CT and CT_SERVICE are required: the runs used CT 123, removed 2026-12-03.
#
#   systemd-run --unit=rocm-ab-coder --collect -E CT=<ct> -E CT_SERVICE=<unit> bash rocm-ab/run-coder.sh
#   ONLY='vk/dflash2-n8|rocm/dflash2-n8' REPS=1 TARGET=24000 ...      # a smoke subset
#   ONLY='vk/nospec|vk/mtp-n2|rocm/dflash2-n8|rocm/mtp-n2' ...        # MTP against each backend's best
set -Eeuo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
VMID="${VMID:-301}"
# No defaults for the container and its unit; card.sh reads them too.
CT="${CT:-}"; CT_SERVICE="${CT_SERVICE:-}"
[ -n "$CT" ] && [ -n "$CT_SERVICE" ] || { echo "usage: CT=<ct> CT_SERVICE=<unit> $0" >&2; exit 2; }
export CT CT_SERVICE
REPS="${REPS:-3}"
RUN="${RUN:-/root/rocm-ab/results/coder-$(date -u +%Y%m%dT%H%M%SZ)}"
CTX="${CTX:-131072}"; PARALLEL="${PARALLEL:-1}"
TARGET="${TARGET:-126000}"
# Concurrent agent sessions, one per slot; set PARALLEL to match.
SESSIONS="${SESSIONS:-1}"
# ubatch per backend: ROCm cannot place buffers in GTT the way RADV does, so a tight fit
# may need a smaller one there.
UB_VK="${UB_VK:-1024}"; UB_ROCM="${UB_ROCM:-1024}"
export AB_OFFSET_MV="${AB_OFFSET_MV:-0}"
SPEC=/opt/rocm-ab/spec
MODEL=/models/Qwen3.8-27B-UD-Q4_K_XL.gguf
DRAFT=/models/Qwen3.8-27B-DFlash2-Q8_0.gguf
# The Q8_0 head the old coder ran; Q6_K (2.6 GiB vs 4.2) is the fallback for a tight fit.
MTP_HEAD="${MTP_HEAD:-/models/Qwen3.8-27B-MTP-ONLY-Q8_0.gguf}"
VK=/opt/rocm-ab/llama-b11018-vulkan
ROCM=/opt/rocm-ab/llama-b11018-rocm
ROCM_LIB=/opt/rocm/core-10.0/lib

# name|backend|model|extra llama-server args
Q8="-ctk q8_0 -ctv q8_0"
DFL2="--spec-type draft-dflash --model-draft ${DRAFT} --spec-draft-n-max 8 --spec-draft-ngl 99 -ctkd q8_0 -ctvd q8_0"
MTP2="--spec-type draft-mtp --model-draft ${MTP_HEAD} --spec-draft-n-max 2 --spec-draft-ngl 99 -ctkd q8_0 -ctvd q8_0"
ARMS=()
for b in vk rocm; do
  ARMS+=("${b}/nospec|${b}|${MODEL}|${Q8}" "${b}/dflash2-n8|${b}|${MODEL}|${Q8} ${DFL2}"
         "${b}/mtp-n2|${b}|${MODEL}|${Q8} ${MTP2}")
done
if [ -n "${ONLY:-}" ]; then
  mapfile -t ARMS < <(printf '%s\n' "${ARMS[@]}" | grep -E "^(${ONLY})\|")
fi

mkdir -p "$RUN"
exec > >(tee -a "${RUN}/driver.log") 2>&1
say(){ printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die(){ say "FATAL: $*"; exit 1; }

# ssh joins its arguments into one remote command line, so quote each one for the remote shell.
vm(){ local ip
  ip=$(qm guest cmd "$VMID" network-get-interfaces | perl -MJSON::PP -e '
    for my $if (@{ decode_json(do { local $/; <STDIN> }) }) { next if $if->{name} eq "lo";
      for my $a (@{ $if->{"ip-addresses"} || [] }) {
        if ($a->{"ip-address-type"} eq "ipv4") { print $a->{"ip-address"}; exit 0 } } } exit 1')
  ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30 "ubuntu@${ip}" "sudo $(printf '%q ' "$@")"; }

# shellcheck disable=SC2016  # expands in the guest
gpu_state(){ vm sh -c 'for d in /sys/class/drm/card*/device; do [ "$(cat $d/vendor 2>/dev/null)" = 0x1002 ] || continue
  h=$(ls -d $d/hwmon/hwmon* | head -1)
  echo "vram_mib=$(( $(cat $d/mem_info_vram_used) / 1048576 )) gtt_mib=$(( $(cat $d/mem_info_gtt_used) / 1048576 )) junction_c=$(( $(cat $h/temp2_input) / 1000 ))"; break; done'; }

stop_arm(){ vm systemctl stop llamacpp-ab 2>/dev/null || true; vm systemctl reset-failed llamacpp-ab 2>/dev/null || true; }

start_arm(){ local backend=$1 model=$2 extra=$3 bin env ub
  if [ "$backend" = vk ]; then
    bin="${VK}/llama-server"; ub=$UB_VK
    env=(-p "Environment=LD_LIBRARY_PATH=${VK}" -p Environment=VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/radeon_icd.json)
  else
    bin="${ROCM}/llama-server"; ub=$UB_ROCM
    env=(-p "Environment=LD_LIBRARY_PATH=${ROCM}:${ROCM_LIB}")
  fi
  # shellcheck disable=SC2086  # $extra is a deliberate word list of flags
  vm systemd-run --unit=llamacpp-ab "${env[@]}" "$bin" --model "$model" --host 127.0.0.1 --port 1234 \
    --n-gpu-layers 99 --ctx-size "$CTX" --parallel "$PARALLEL" --flash-attn on \
    --batch-size 4096 --ubatch-size "$ub" --jinja --reasoning-format auto --reasoning off \
    --cache-ram 0 --metrics --alias ab $extra >/dev/null; }

wait_up(){ local t=0
  until vm curl -fsS -m 4 http://127.0.0.1:1234/health >/dev/null 2>&1; do
    vm systemctl is-active --quiet llamacpp-ab || return 1
    sleep 5; t=$((t + 5)); [ "$t" -lt 900 ] || return 1
  done
  say "    up in ${t}s"; }

guard(){ local gpci
  vm systemctl is-active --quiet rocm-ab-guard && return 0
  # shellcheck disable=SC2016  # expands in the guest
  gpci=$(vm sh -c 'for d in /sys/class/drm/card*/device; do [ -d "$d/hwmon" ] && [ "$(cat $d/vendor 2>/dev/null)" = 0x1002 ] && basename "$(readlink -f "$d")"; done | sort -u')
  [ "$(wc -w <<<"$gpci")" = 1 ] || die "guest amdgpu card ambiguous: '${gpci}'"
  vm systemd-run --unit=rocm-ab-guard --collect -E CARDS="$gpci" -E PATTERNS=llama-server -E LIMIT=100 \
    -E LOG=/opt/rocm-ab/guard.log bash /opt/rocm-ab/thermal-guard.sh >/dev/null
  sleep 3; vm systemctl is-active --quiet rocm-ab-guard || die "guest thermal guard did not start"; }

restore(){ local rc=$?
  say "restoring production (exit ${rc})"
  "${HERE}/card.sh" restore || say "🔴 RESTORE FAILED — run card.sh status and restore by hand"; }

main(){
  local gov out rep i n name backend model extra since safe
  gov="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
  [ "$gov" = schedutil ] || die "CPU governor is ${gov}, expected schedutil"
  [ "$SESSIONS" -le "$PARALLEL" ] || die "SESSIONS=${SESSIONS} exceeds PARALLEL=${PARALLEL}"
  say "run=${RUN} reps=${REPS} ctx=${CTX} parallel=${PARALLEL} sessions=${SESSIONS} target=${TARGET} ubatch vk=${UB_VK} rocm=${UB_ROCM} arms=${#ARMS[@]} offset=${AB_OFFSET_MV}mV"
  trap restore EXIT
  if grep -q running <<<"$(pct status "$CT")"; then pct exec "$CT" -- systemctl disable --now "$CT_SERVICE"; fi
  grep -q running <<<"$(qm status "$VMID")" || "${HERE}/card.sh" to-vm
  vm tee "${SPEC}/agent-sim.py" >/dev/null <"${HERE}/agent-sim.py"
  # Every model and draft file the selected arms load, plus the harness itself.
  local files=("${SPEC}/agent-sim.py" "${SPEC}/deep-context.txt" "${VK}/llama-server" "${ROCM}/llama-server") arm
  for arm in "${ARMS[@]}"; do
    IFS='|' read -r _ _ model extra <<<"$arm"
    files+=("$model")
    [[ $extra =~ --model-draft\ ([^ ]+) ]] && files+=("${BASH_REMATCH[1]}")
  done
  for f in $(printf '%s\n' "${files[@]}" | sort -u); do
    vm test -r "$f" || die "missing in the guest: ${f}"
  done
  guard
  out="${SPEC}/$(basename "$RUN").jsonl"
  n=${#ARMS[@]}
  for rep in $(seq 1 "$REPS"); do
    for i in $(seq 0 $((n - 1))); do
      IFS='|' read -r name backend model extra <<<"${ARMS[$(( (i + rep - 1) % n ))]}"
      safe=${name//\//_}
      say "rep ${rep} arm ${name}"
      stop_arm
      since="@$(date +%s)"
      start_arm "$backend" "$model" "$extra"
      if ! wait_up; then
        say "    🔴 ${name} failed to load"
        vm journalctl -u llamacpp-ab --no-pager -o cat --since "$since" >"${RUN}/${safe}-rep${rep}-fail.log" 2>&1 || true
        continue
      fi
      say "    loaded: $(gpu_state)"
      # Session s starts reading at a different eighth of the ~935 KB corpus.
      pids=(); labels=(a b c d)
      for s in $(seq 1 "$SESSIONS"); do
        vm python3 "${SPEC}/agent-sim.py" --arm "$name" --rep "$rep" --corpus "${SPEC}/deep-context.txt" \
          --target "$TARGET" --out "$out" --session "${labels[s - 1]}" --offset $(( (s - 1) * 116000 )) &
        pids+=("$!")
      done
      for p in "${pids[@]}"; do wait "$p" || say "    🔴 a session failed"; done
      say "    after: $(gpu_state)"
      vm journalctl -u llamacpp-ab --no-pager -o cat --since "$since" >"${RUN}/${safe}-rep${rep}.log" 2>&1 || true
    done
  done
  stop_arm
  vm cat "$out" >"${RUN}/results.jsonl"
  say "done: ${RUN}/results.jsonl ($(wc -l <"${RUN}/results.jsonl") rows)"
}

main "$@"
