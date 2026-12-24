#!/usr/bin/env bash
# Hand the V620s to one of the containers that use them: the DeepSeek-V4.1-Flash containers
# (README.md), CT 125 ds41-strata (NemoChonk on llama.cpp), CT 126 ds41-llama (llama.cpp, two cards),
# CT 127 ds41-maya (Project Maya, one card) or CT 128 ds41-maya2 (Project Maya, two cards), and
# CT 130 qwen4 (Qwen4-35B-A3B on llama.cpp's Vulkan build, ../qwen4/README.md). Runs on the
# Proxmox HOST as root, after the container's provisioner (create-lxc-ds41-engine.sh,
# ../qwen4/create-lxc-qwen4.sh).
#
#   ./ds41-host.sh take <125|126|127|128|130>   # that container's cards to it; the other ones
#                                               # stopped with autostart off
#   ./ds41-host.sh status
#
# CT 125, CT 126, CT 128 and CT 130 take both cards (TWO_CARD_CTS): CT 125's unit sets
# HIP_VISIBLE_DEVICES=0,1 (nemochonk-llama.service), CT 126's llama.cpp loads split the model over both
# cards since 2026-12-14, CT 128's Maya config passes `--tp 2`, and CT 130's servers name the
# Vulkan devices they use. CT 127 takes GPU 2 (0000:83:00.0) alone, as in its earlier A/B
# runs, and GPU 1 (0000:03:00.0) is idle meanwhile.
#
# `take` keeps the lab's two invariants, across a host reboot too: no two containers own a
# card, and the thermal watchdog maps each card to the workload on it.
# The map entry is `<ct>:@container`: a trip stops the whole container. Only the container
# holding the cards starts at boot. The other ones can still be started by hand for CPU work,
# without a card and with SHARED_MEMORY_MIB.
#
# The containers are unprivileged and take their cards through Proxmox device entries. Their
# device cgroup still allows every device no rule denies, and KFD reports every GPU whose
# render node the cgroup allows; with GPU 1 in that list but not passed in, ROCm 10 fails
# ("Failed to set mem policy for GPU") and finds no device (../strata/README.md). So a
# one-card `take` also denies GPU 1's DRM nodes; a two-card one passes both cards in and
# denies neither.
set -Eeuo pipefail

readonly DS_CTS="125 126 127 128 130"
# The containers that take both cards; the others take GPU 2 alone. A container's engine
# config names the GPUs it uses, so a change here goes with a change there.
readonly TWO_CARD_CTS="125 126 128 130"
# The containers whose engine uses Vulkan (RADV) rather than ROCm: `take` counts the GPUs
# Vulkan lists there, and ROCm's elsewhere.
readonly VULKAN_CTS="130"
readonly LXC_CONF_DIR="${LXC_CONF_DIR:-/etc/pve/lxc}"
readonly CT120_CONF="${CT120_CONF:-${LXC_CONF_DIR}/120.conf}"
readonly STATE_DIR="${STATE_DIR:-/root/ds41}"
readonly DRI_BY_PATH="${DRI_BY_PATH:-/dev/dri/by-path}"
readonly WATCHDOG_ENV="${WATCHDOG_ENV:-/etc/gpu-thermal-watchdog.env}"
readonly KFD_NODE="${KFD_NODE:-/dev/kfd}"
readonly MEMINFO="${MEMINFO:-/proc/meminfo}"
readonly GPU1_PCI='0000:03:00.0'
readonly GPU2_PCI='0000:83:00.0'
# Left to the host after the card holder's limit and every other running guest's.
readonly HOST_RESERVE_MIB="${HOST_RESERVE_MIB:-16384}"
# A container's limit without a card, as its provisioner creates it.
readonly SHARED_MEMORY_MIB="${SHARED_MEMORY_MIB:-65536}"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

require_root() { [ "$(id -u)" -eq 0 ] || die "run as root on the Proxmox host"; }
ct_state() { pct status "$1" 2>/dev/null | awk '{print $2}'; }
ct_exists() { [ -n "$(ct_state "$1")" ]; }
onboot_of() { pct config "$1" | awk -F': ' '$1 == "onboot" {v = $2} END {print v + 0}'; }
memory_of() { pct config "$1" | awk -F': ' '$1 == "memory" {print $2}'; }
current_map() { grep -m1 '^GPU_SERVICE_MAP=' "$WATCHDOG_ENV" 2>/dev/null | cut -d= -f2-; }
map_entry() { current_map | tr ',' '\n' | grep "^$1=" | cut -d= -f2- || true; }  # <pci>
conf_of() { echo "${LXC_CONF_DIR}/$1.conf"; }
holds_gpu() { grep -qE '^dev[0-9]+: /dev/dri/' "$(conf_of "$1")"; }  # <ct>
two_card() { [[ " ${TWO_CARD_CTS} " == *" $1 "* ]]; }  # <ct>
vulkan_ct() { [[ " ${VULKAN_CTS} " == *" $1 "* ]]; }  # <ct>
gpu_name() { if [ "$1" = "$GPU1_PCI" ]; then echo "GPU 1"; else echo "GPU 2"; fi; }  # <pci>

cards_of() {  # <ct>: the PCI addresses of the cards it takes, GPU 2 first
  if two_card "$1"; then echo "$GPU2_PCI $GPU1_PCI"; else echo "$GPU2_PCI"; fi
}

set_watchdog_map() {  # <map>
  local want="$1"
  [ -f "$WATCHDOG_ENV" ] || die "${WATCHDOG_ENV} missing: no thermal watchdog to point at the container"
  [ "$(current_map)" = "$want" ] && return 0
  cp -a "$WATCHDOG_ENV" "${STATE_DIR}/gpu-thermal-watchdog.env.bak.$(date -u +%Y%m%dT%H%M%SZ)"
  if grep -q '^GPU_SERVICE_MAP=' "$WATCHDOG_ENV"; then
    sed -i "s|^GPU_SERVICE_MAP=.*|GPU_SERVICE_MAP=${want}|" "$WATCHDOG_ENV"
  else
    printf 'GPU_SERVICE_MAP=%s\n' "$want" >>"$WATCHDOG_ENV"
  fi
  systemctl restart gpu-thermal-watchdog
  log "watchdog map -> ${want}"
}

# GPU 1's entry for a workload outside these containers (a rebuilt CT 120), if the map has
# one. An entry naming one of them goes: `take` releases the other ones,
# and a one-card container leaves GPU 1 idle, with no entry.
gpu1_other_entry() {
  current_map | tr ',' '\n' | grep "^${GPU1_PCI}=" | grep -vE "^${GPU1_PCI}=(${DS_CTS// /|}):" || true
}

watchdog_map_for() {  # <ct>: each card it takes to <ct>:@container
  local ct="$1" gpu1
  if two_card "$ct"; then
    echo "${GPU1_PCI}=${ct}:@container,${GPU2_PCI}=${ct}:@container"
  else
    gpu1="$(gpu1_other_entry)"
    echo "${gpu1:+${gpu1},}${GPU2_PCI}=${ct}:@container"
  fi
}

node_of() {  # <pci> <card|render>: the card's real node name, e.g. renderD128
  local n
  n="$(basename "$(readlink -f "${DRI_BY_PATH}/pci-$1-$2")")"
  [[ $n =~ ^(card|renderD)[0-9]+$ ]] || die "${DRI_BY_PATH}/pci-$1-$2 does not resolve to a DRM node"
  echo "$n"
}

ct_gid() { pct exec "$1" -- getent group "$2" | cut -d: -f3; }  # <ct> <group>

# A config holds a card when it passes the card's render node through: as a device entry at
# the real name (CT 125-128), or as a by-path mount entry (CT 120's provisioner).
holds_card() {  # <conf> <pci>
  local render
  render="$(node_of "$2" render 2>/dev/null)" || return 1
  grep -qE "^dev[0-9]+: /dev/dri/${render},|pci-$2-render" "$1" 2>/dev/null
}

cards_held() {  # <conf>: e.g. "GPU 2 + GPU 1"
  local pci out=""
  for pci in "$GPU2_PCI" "$GPU1_PCI"; do
    if holds_card "$1" "$pci"; then out+="${out:+ + }$(gpu_name "$pci")"; fi
  done
  echo "${out:-none}"
}

holders_of() {  # <pci>: the containers whose config holds the card
  local ct out=""
  if holds_card "$CT120_CONF" "$1"; then out="CT 120"; fi
  for ct in $DS_CTS; do
    if holds_card "$(conf_of "$ct")" "$1"; then out+="${out:+, }CT ${ct}"; fi
  done
  echo "${out:-none}"
}

# The memory every running guest but <ct> leaves, less the host reserve.
dev_memory_mib() {  # <ct>
  local total others=0 id m
  total=$(( $(awk '/^MemTotal:/ {print $2}' "$MEMINFO") / 1024 ))
  for id in $(pct list | awk 'NR > 1 && $2 == "running" {print $1}'); do
    [ "$id" = "$1" ] && continue
    m="$(memory_of "$id")"
    others=$(( others + ${m:-512} ))
  done
  for id in $(qm list | awk 'NR > 1 && $3 == "running" {print $1}'); do
    m="$(qm config "$id" | awk -F': ' '$1 == "memory" {print $2}')"
    others=$(( others + ${m:-512} ))
  done
  echo $(( total - others - HOST_RESERVE_MIB ))
}

# /dev/kfd and the render and card nodes of each card <ct> takes, GPU 2's first, at their
# real names: HIP opens /dev/dri/renderD*, and a different name inside the container breaks
# DRM authentication (../README.md). Returns 1 when it changed the entries, which a
# container restart applies.
attach_gpus() {  # <ct>
  local ct="$1" conf pci render card rgid vgid want have e n=1 desc=""
  local -a entries=() args=()
  conf="$(conf_of "$ct")"
  rgid="$(ct_gid "$ct" render)"; vgid="$(ct_gid "$ct" video)"
  [[ $rgid =~ ^[0-9]+$ && $vgid =~ ^[0-9]+$ ]] || die "CT ${ct} has no render or video group"
  entries=("dev0: ${KFD_NODE},gid=${rgid},mode=0660")
  for pci in $(cards_of "$ct"); do
    render="$(node_of "$pci" render)"; card="$(node_of "$pci" card)"
    entries+=("dev${n}: /dev/dri/${render},gid=${rgid},mode=0660"
      "dev$((n + 1)): /dev/dri/${card},gid=${vgid},mode=0660")
    desc+="${desc:+; }$(gpu_name "$pci") (${pci}) as ${render}, ${card}"
    n=$((n + 2))
  done
  want="$(printf '%s\n' "${entries[@]}")"
  have="$(grep -E '^dev[0-9]+: ' "$conf" || true)"
  [ "$have" = "$want" ] && return 0
  [ -z "$(grep -vE "^dev[0-9]+: (${KFD_NODE}|/dev/dri/)" <<<"$have" || true)" ] \
    || die "CT ${ct} passes through other devices; review ${conf}"
  detach_gpus "$ct"
  for e in "${entries[@]}"; do args+=("--${e%%: *}" "${e#*: }"); done
  pct set "$ct" "${args[@]}"
  log "CT ${ct}: ${desc}, with /dev/kfd"
  return 1
}

# Rewrite in place from a filtered copy: /etc/pve is the cluster filesystem.
strip_drm_denies() {  # <ct>
  local conf
  conf="$(conf_of "$1")"
  grep -q '^lxc.cgroup2.devices.deny: c 226:' "$conf" || return 0
  grep -v '^lxc.cgroup2.devices.deny: c 226:' "$conf" >"${STATE_DIR}/$1.conf.new" || true
  cat "${STATE_DIR}/$1.conf.new" >"$conf"
  rm -f "${STATE_DIR}/$1.conf.new"
}

# GPU 1's render and card nodes in <ct>'s device cgroup: denied at their current minors when
# <ct> takes GPU 2 alone, no deny rules when it takes both cards. Returns 1 when it changed
# the rules, which a container restart applies.
set_gpu1_denies() {  # <ct>
  local ct="$1" conf kind node want="" have
  conf="$(conf_of "$ct")"
  if ! two_card "$ct"; then
    for kind in render card; do
      node="$(readlink -f "${DRI_BY_PATH}/pci-${GPU1_PCI}-${kind}")"
      [ "$(stat -L -c %F "$node" 2>/dev/null)" = "character special file" ] \
        || die "${DRI_BY_PATH}/pci-${GPU1_PCI}-${kind} does not resolve to a device node"
      want+="lxc.cgroup2.devices.deny: c 226:$((16#$(stat -c %T "$node"))) rwm"$'\n'
    done
  fi
  have="$(grep '^lxc.cgroup2.devices.deny: c 226:' "$conf" || true)"
  [ "$have" = "${want%$'\n'}" ] && return 0
  cp -a "$conf" "${STATE_DIR}/${ct}.conf.bak.$(date -u +%Y%m%dT%H%M%SZ)"
  strip_drm_denies "$ct"
  if [ -n "$want" ]; then
    printf '%s' "$want" >>"$conf"
    log "CT ${ct} denies GPU 1's DRM nodes: $(grep -o 'c 226:[0-9]*' <<<"$want" | paste -sd' ' -)"
  else
    log "CT ${ct}: GPU 1's DRM deny rules removed"
  fi
  return 1
}

detach_gpus() {  # <ct>
  local keys
  keys="$(grep -E "^dev[0-9]+: (${KFD_NODE}|/dev/dri/)" "$(conf_of "$1")" | cut -d: -f1 || true)"
  [ -n "$keys" ] || return 0
  pct set "$1" --delete "$(paste -sd, - <<<"$keys")"
  log "CT $1: removed $(paste -sd' ' - <<<"$keys")"
}

stop_ct() {  # <ct>
  [ "$(ct_state "$1")" = running ] || return 0
  log "stopping CT $1"
  pct shutdown "$1" --timeout 60 || pct stop "$1"
}

start_ct() {  # <ct>
  [ "$(ct_state "$1")" = running ] || { log "starting CT $1"; pct start "$1"; }
  for _ in $(seq 1 30); do
    pct exec "$1" -- test -d /run/systemd/system 2>/dev/null && return 0
    sleep 2
  done
  die "CT $1 did not come up"
}

hip_devices() {  # <ct>: the GPUs ROCm lists for the agent user, on its login PATH
  pct exec "$1" -- runuser -u agent -- bash -lc rocminfo 2>/dev/null \
    | grep -cE '^[[:space:]]+Name:[[:space:]]+gfx[0-9a-f]+[[:space:]]*$' || true
}

vulkan_devices() {  # <ct>: the discrete GPUs Vulkan lists for the llamacpp user
  pct exec "$1" -- runuser -u llamacpp -- vulkaninfo --summary 2>/dev/null \
    | grep -c 'PHYSICAL_DEVICE_TYPE_DISCRETE_GPU' || true
}

gpus_seen() {  # <ct>: the GPUs its engine's runtime lists
  if vulkan_ct "$1"; then vulkan_devices "$1"; else hip_devices "$1"; fi
}

runtime_of() { if vulkan_ct "$1"; then echo Vulkan; else echo ROCm; fi; }  # <ct>

# A container without a card: stopped, no autostart, the shared memory limit,
# no GPU entries and no deny rules.
release() {  # <ct>
  ct_exists "$1" || return 0
  stop_ct "$1"
  if [ "$(onboot_of "$1")" != 0 ] || [ "$(memory_of "$1")" != "$SHARED_MEMORY_MIB" ]; then
    pct set "$1" --onboot 0 --memory "$SHARED_MEMORY_MIB"
  fi
  detach_gpus "$1"
  strip_drm_denies "$1"
}

preflight_take() {  # <ct>
  local ct="$1" pci
  [[ " ${DS_CTS} " == *" ${ct} "* ]] || die "take one of: ${DS_CTS}"
  ct_exists "$ct" || die "CT ${ct} does not exist; its provisioner creates it"
  # CT 120 was removed on 2026-12-07; this catches a rebuilt CT 120 that mounts a card <ct>
  # takes. One of DS_CTS holding a card is no conflict: `take` releases it.
  for pci in $(cards_of "$ct"); do
    if grep -q "pci-${pci}-render" "$CT120_CONF" 2>/dev/null; then
      die "CT 120 holds $(gpu_name "$pci") (${pci}); remove its entries from ${CT120_CONF} first"
    fi
  done
  [ "$(stat -L -c %F "$KFD_NODE" 2>/dev/null)" = "character special file" ] || die "the host has no ${KFD_NODE}"
  # Both cards' nodes: a one-card take denies GPU 1's, a two-card take passes them in.
  for pci in "$GPU2_PCI" "$GPU1_PCI"; do
    node_of "$pci" render >/dev/null; node_of "$pci" card >/dev/null
  done
}

take() {  # <ct>
  local ct="$1" other restart=false mem
  local -a cards=()
  preflight_take "$ct"
  read -ra cards <<<"$(cards_of "$ct")"
  install -d -m 0700 "$STATE_DIR"
  for other in $DS_CTS; do
    [ "$other" = "$ct" ] || release "$other"
  done

  set_watchdog_map "$(watchdog_map_for "$ct")"
  # The device entries take the container's own group IDs.
  start_ct "$ct"
  attach_gpus "$ct" || restart=true
  set_gpu1_denies "$ct" || restart=true
  mem="$(dev_memory_mib "$ct")"
  [ "$mem" -gt "$SHARED_MEMORY_MIB" ] || die "only ${mem} MiB left for CT ${ct}; check the other guests' limits"
  if [ "$(memory_of "$ct")" != "$mem" ] || [ "$(onboot_of "$ct")" != 1 ]; then
    pct set "$ct" --memory "$mem" --onboot 1
    log "CT ${ct} memory -> ${mem} MiB, autostart on"
  fi
  if [ "$restart" = true ]; then
    stop_ct "$ct"
    start_ct "$ct"
  fi
  [ "$(gpus_seen "$ct")" = "${#cards[@]}" ] \
    || die "$(runtime_of "$ct") does not list exactly ${#cards[@]} GPU(s) in CT ${ct}"
}

status() {
  local ct d pci map
  for ct in $DS_CTS; do
    ct_exists "$ct" || continue
    printf -- '--- CT %s: %s, onboot=%s, memory=%s MiB, cards: %s ---\n' "$ct" "$(ct_state "$ct")" \
      "$(onboot_of "$ct")" "$(memory_of "$ct")" "$(cards_held "$(conf_of "$ct")")"
    grep -E '^(dev[0-9]+: |lxc.cgroup2.devices.deny: )' "$(conf_of "$ct")" | sed 's/^/  /' || echo "  (no devices)"
    if [ "$(ct_state "$ct")" = running ] && holds_gpu "$ct"; then
      echo "  $(runtime_of "$ct") lists $(gpus_seen "$ct") GPU(s)"
    fi
  done
  echo "--- watchdog map: $(current_map) ---"
  for pci in "$GPU1_PCI" "$GPU2_PCI"; do
    d="/sys/bus/pci/devices/${pci}"
    map="$(map_entry "$pci")"
    printf '  %s %s  held by %s  watchdog %s  vram=%5s MiB  gtt=%5s MiB\n' "$(gpu_name "$pci")" "$pci" \
      "$(holders_of "$pci")" "${map:-none}" \
      "$(( $(cat "${d}/mem_info_vram_used" 2>/dev/null || echo 0) / 1048576 ))" \
      "$(( $(cat "${d}/mem_info_gtt_used" 2>/dev/null || echo 0) / 1048576 ))"
  done
}

case "${1:-status}" in
  take) require_root; take "${2:-}" ;;
  status) ;;
  *) die "usage: $0 {take <${DS_CTS// /|}>|status}" ;;
esac
status
