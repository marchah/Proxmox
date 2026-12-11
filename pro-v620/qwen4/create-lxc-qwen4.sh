#!/usr/bin/env bash

set -Eeuo pipefail

# CT 130 `qwen4`: Qwen4-35B-A3B (Unsloth UD-Q4_K_XL, vision on) on llama.cpp's prebuilt
# Vulkan release, for coding agents across both V620s. Runs on the Proxmox HOST as root.
# It creates the container without a card; ../ds41/ds41-host.sh take 130 gives it both
# cards, stops whichever container held them and points the thermal watchdog at CT 130.
# Then `pct exec 130 -- /usr/local/bin/qwen4-layout <split|tensor|pair>` starts a server layout. See
# README.md.

# --- Config (override any via VAR=value) -------------------------------------
VMID="${VMID:-130}"
LXC_HOSTNAME="${LXC_HOSTNAME:-qwen4}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
# The newest build of this release's standard template, unless TEMPLATE names one.
UBUNTU_RELEASE="${UBUNTU_RELEASE:-24.04}"
TEMPLATE="${TEMPLATE:-}"
ROOT_STORAGE="${ROOT_STORAGE:-local-lvm}"
ROOT_SIZE_GB="${ROOT_SIZE_GB:-32}"
# Every layer runs on the cards; the CPU runs the server, the n-gram table lookups and,
# with --no-mmproj-offload, the vision encoder.
CORES="${CORES:-16}"
# The limit without a card. ds41-host.sh take raises it to what the other guests leave.
MEMORY_MB="${MEMORY_MB:-65536}"
SWAP_MB="${SWAP_MB:-0}"
BRIDGE="${BRIDGE:-vmbr0}"
# Fixed MAC so the router's DHCP reservation is deterministic: BC:24:11:C0:DE:<VMID's last two digits>.
MAC="${MAC:-BC:24:11:C0:DE:${VMID: -2}}"
# ds41-host.sh take turns autostart on for the container holding the cards.
START_ON_BOOT="${START_ON_BOOT:-0}"

# The shared GGUF store read-only, and the directory results come back through. Container
# UID 1000 is host UID 101000 in an unprivileged container.
MODELS_DIR="${MODELS_DIR:-/mnt/models/store}"
DEV_DIR="${DEV_DIR:-/mnt/models/store/dev}"
DEV_DIR_OWNER="${DEV_DIR_OWNER:-101000:101000}"

# Pinned llama.cpp prebuilt Vulkan release. Bump TAG and SHA256 together, from
# https://github.com/ggml-org/llama.cpp/releases (the asset's digest). Qwen4 needs b12971+;
# b13098+ has #33710, the Vulkan hyper-connection fusion fix.
readonly LLAMACPP_RELEASE_TAG="b13101"
readonly LLAMACPP_ASSET="llama-${LLAMACPP_RELEASE_TAG}-bin-ubuntu-vulkan-x64.tar.gz"
readonly LLAMACPP_ASSET_URL="https://github.com/ggml-org/llama.cpp/releases/download/${LLAMACPP_RELEASE_TAG}/${LLAMACPP_ASSET}"
readonly LLAMACPP_SHA256="23e72df0717ae62589f03a8b9e23191dca8ef17d6d7015c733c797e4e48ae9a2"

# Unsloth's UD-Q4_K_XL in two shards: the first holds the model and its MTP head
# (block 40, 24.72 GB), the second only the n-gram table (`per_layer_token_embd`, IQ4_NL,
# 11.52 GB), which llama.cpp's default lazy mode reads from disk. The F16 vision projector
# is 0.90 GB, and the DFlash 2 drafter (`-md`, `--spec-type draft-dflash2`) 0.43 GB. Bump
# MODEL_REVISION and the checksums together, from the repo's file list.
readonly MODEL_REPO="unsloth/Qwen4-35B-A3B-GGUF"
readonly MODEL_REVISION="3260a77d6f04ad2a5b227b1915b6a1d148140fad"
readonly MODEL_FILES=(
  "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf df7f699db92f4950ec820c89925eb40d912ea6a4c3f0388610b37ffe8a9421e6"
  "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf 419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4"
  "mmproj-F16.gguf 3805de49141d2695d7d399ec67766b9f9d9b5f7b00050c1f3e78b3793be77ac6"
  "MTP/dflash-Qwen4-35B-A3B-Q8_0.gguf 641fb7844ce537112ac48b6a73d24dc5069eddb206e8a4f9e2fe21511640546c"
)
readonly MODEL_SUBDIR="hf/${MODEL_REPO#*/}"
readonly MODEL_SHARD="UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf"
readonly MMPROJ_FILE="mmproj-F16.gguf"
# The id /v1/models reports; OpenAI requests set "model" to it.
readonly MODEL_ALIAS="qwen4-35b-a3b"

usage() {
  cat <<USAGE
Create CT ${VMID} (${LXC_HOSTNAME}): Qwen4-35B-A3B on llama.cpp ${LLAMACPP_RELEASE_TAG} (Vulkan) for the V620s.

  ./create-lxc-qwen4.sh             # create, or configure an existing CT ${VMID} in place
  ../ds41/ds41-host.sh take ${VMID}       # both cards to CT ${VMID}; the DeepSeek containers stopped
  pct exec ${VMID} -- /usr/local/bin/qwen4-layout split  # one server on both cards, :1234

Layouts: split (layers across both cards), tensor (tensor split, experimental), pair (one
server per card, :1235 and :1236), off. Each server's settings are in /etc/qwen4/<name>.env.

The model downloads on the host into ${MODELS_DIR}/${MODEL_SUBDIR}/, which the container
mounts read-only at /models; /models-dev is writable.
USAGE
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }

require_root() { [[ ${EUID} -eq 0 ]] || die "run this script as root on the Proxmox host"; }
require_command() { command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"; }
run_in_container() { pct exec "${VMID}" -- "$@"; }
container_exists() { pct status "${VMID}" >/dev/null 2>&1; }

resolve_template() {
  [[ -n ${TEMPLATE} ]] && return
  pveam update >/dev/null
  TEMPLATE="$(pveam available --section system | awk '{print $2}' \
    | grep -E "^ubuntu-${UBUNTU_RELEASE}-standard_.*_amd64\.tar\.zst$" | sort -V | tail -1)"
  [[ -n ${TEMPLATE} ]] || die "pveam lists no ubuntu-${UBUNTU_RELEASE}-standard template"
}

download_template_if_missing() {
  [[ -f "/var/lib/vz/template/cache/${TEMPLATE}" ]] && return
  log "Downloading LXC template ${TEMPLATE}"
  pveam download "${TEMPLATE_STORAGE}" "${TEMPLATE}"
}

prepare_host_dirs() {
  [[ -d ${MODELS_DIR} ]] || die "${MODELS_DIR} is missing; is the models store mounted?"
  install -d -m 0755 "${DEV_DIR}"
  chown "${DEV_DIR_OWNER}" "${DEV_DIR}"
}

# On the host, so the read-only store gets the files: resumable, then checked.
download_model() {
  local entry path sha dest owner
  owner="$(stat -c '%u:%g' "${MODELS_DIR}")"
  for entry in "${MODEL_FILES[@]}"; do
    read -r path sha <<<"${entry}"
    dest="${MODELS_DIR}/${MODEL_SUBDIR}/${path}"
    if [[ -f ${dest} ]] && printf '%s  %s\n' "${sha}" "${dest}" | sha256sum --check --status -; then
      log "${path}: present, checksum matches"
      continue
    fi
    log "Downloading ${MODEL_REPO}@${MODEL_REVISION:0:12} ${path}"
    install -d -m 0755 -o "${owner%:*}" -g "${owner#*:}" "$(dirname "${dest}")"
    curl --fail --location --retry 5 --continue-at - --output "${dest}.part" \
      "https://huggingface.co/${MODEL_REPO}/resolve/${MODEL_REVISION}/${path}"
    printf '%s  %s\n' "${sha}" "${dest}.part" | sha256sum --check - \
      || die "${path}: checksum mismatch; ${dest}.part kept for inspection"
    mv "${dest}.part" "${dest}"
    chown "${owner}" "${dest}"
    chmod 0644 "${dest}"
  done
}

create_container() {
  if container_exists; then
    log "CT ${VMID} exists; configuring it in place"
    return
  fi
  log "Creating LXC ${VMID} (${LXC_HOSTNAME}) from ${TEMPLATE}, mac=${MAC}"
  # nesting=1: systemd in an unprivileged container cannot start logind without it.
  # No guest firewall: CT 130 serves its API to the LAN, as CT 125 does.
  pct create "${VMID}" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" \
    --hostname "${LXC_HOSTNAME}" \
    --cores "${CORES}" \
    --memory "${MEMORY_MB}" \
    --swap "${SWAP_MB}" \
    --rootfs "${ROOT_STORAGE}:${ROOT_SIZE_GB}" \
    --net0 "name=eth0,bridge=${BRIDGE},ip=dhcp,hwaddr=${MAC},type=veth" \
    --unprivileged 1 \
    --features "nesting=1" \
    --onboot "${START_ON_BOOT}" \
    --timezone host \
    --ostype ubuntu
}

configure_container() {
  local conf="/etc/pve/lxc/${VMID}.conf"
  log "Mounts: /models read-only, /models-dev writable"
  pct set "${VMID}" --mp0 "${MODELS_DIR},mp=/models,ro=1" --mp1 "${DEV_DIR},mp=/models-dev"
  # Vulkan pins host memory for transfers; an unprivileged container cannot raise
  # RLIMIT_MEMLOCK itself.
  if ! grep -q '^lxc.prlimit.memlock:' "${conf}"; then
    printf 'lxc.prlimit.memlock: unlimited\n' >>"${conf}"
  fi
}

start_container() {
  if [[ "$(pct status "${VMID}" | awk '{print $2}')" != running ]]; then
    log "Starting LXC ${VMID}"
    pct start "${VMID}"
  fi
  for _ in {1..60}; do
    if run_in_container test -d /run/systemd/system >/dev/null 2>&1 \
        && run_in_container getent hosts archive.ubuntu.com >/dev/null 2>&1; then
      return
    fi
    sleep 2
  done
  die "container did not come up with DNS in time"
}

install_stack() {
  log "Mesa (kisak PPA), llama.cpp ${LLAMACPP_RELEASE_TAG}, the qwen4@ units and qwen4-layout"
  pct exec "${VMID}" -- bash -s -- \
    "${LLAMACPP_RELEASE_TAG}" "${LLAMACPP_ASSET_URL}" "${LLAMACPP_SHA256}" \
    "/models/${MODEL_SUBDIR}/${MODEL_SHARD}" "/models/${MODEL_SUBDIR}/${MMPROJ_FILE}" \
    "${MODEL_ALIAS}" <<'CONTAINER_SCRIPT'
set -Eeuo pipefail
TAG="$1"; URL="$2"; SHA="$3"; MODEL_PATH="$4"; MMPROJ_PATH="$5"; ALIAS="$6"
export DEBIAN_FRONTEND=noninteractive

# 1. Mesa from the kisak PPA (noble ships 25.2; the PPA tracks 26.x). Without the
# libglvnd/EGL stack the loader can report no Vulkan device (llama.cpp #16138).
apt-get update
apt-get install -y software-properties-common
add-apt-repository -y ppa:kisak/kisak-mesa
apt-get install -y ca-certificates curl jq tar libatomic1 libgomp1 mesa-vulkan-drivers \
  libvulkan1 vulkan-tools libglvnd0 libgl1 libglx0 libegl1 python3

# 2. UID 1000, as in the other GPU containers; video and render open the card nodes.
id llamacpp >/dev/null 2>&1 || useradd --uid 1000 --create-home --shell /bin/bash llamacpp
usermod -aG video,render llamacpp

# 3. The pinned release, checked; `current` keeps the unit's path across bumps.
install -d /opt/llamacpp
if [[ ! -x "/opt/llamacpp/llama-${TAG}/llama-server" ]]; then
  tarball="$(mktemp)"
  curl --fail --show-error --silent --location --output "${tarball}" "${URL}"
  printf '%s  %s\n' "${SHA}" "${tarball}" | sha256sum --check -
  tar -xzf "${tarball}" -C /opt/llamacpp
  rm -f "${tarball}"
fi
ln -sfn "/opt/llamacpp/llama-${TAG}" /opt/llamacpp/current

# 4. Settings: common.env for the model, one env file per server. Comments stay on their
# own lines. Existing server files are kept, so a re-run does not undo a test's edits.
install -d /etc/qwen4
cat >/etc/qwen4/common.env <<EOF
LLAMACPP_DIR=/opt/llamacpp/current
MODEL_PATH=${MODEL_PATH}
MMPROJ_PATH=${MMPROJ_PATH}
MODEL_ALIAS=${ALIAS}
EOF
write_server() {  # <name> <port> <devices> <split mode> <slots> <comment>
  [[ -f "/etc/qwen4/$1.env" ]] && return 0
  cat >"/etc/qwen4/$1.env" <<EOF
# $6
PORT=$2
DEVICES=$3
SPLIT_MODE=$4
PARALLEL=$5
# Tokens per slot; --ctx-size is PARALLEL times this, without a unified KV pool.
CTX_PER_SLOT=131072
# f16 or q8_0, for K and V both. q8_0 stopped Qwen3.8-27B's thinking (2026-08-22).
KV_TYPE=f16
# on: the vision encoder on the server's first device; off: on the CPU.
MMPROJ_OFFLOAD=on
# More llama-server flags, quoted: EXTRA_ARGS="--spec-type draft-mtp --spec-draft-n-max 3"
EXTRA_ARGS=
EOF
}
write_server split 1234 Vulkan0,Vulkan1 layer 8 "One server on both cards, layers split between them."
write_server tensor 1234 Vulkan0,Vulkan1 tensor 8 "One server on both cards, tensors split between them (experimental)."
# RADV numbers the cards by PCI bus: Vulkan0 is GPU 1 (0000:03:00.0), Vulkan1 is GPU 2
# (0000:83:00.0), checked on 2026-12-09 against each card's VRAM.
write_server gpu1 1235 Vulkan0 none 1 "One server on GPU 1, 0000:03:00.0 (layout pair)."
write_server gpu2 1236 Vulkan1 none 1 "One server on GPU 2, 0000:83:00.0 (layout pair)."

# 5. The server. --fit off: llama.cpp's fit over-commits on RADV and spills silently.
# --reasoning-format deepseek returns thinking in reasoning_content, which agents replay.
cat >/usr/local/bin/qwen4-serve <<'EOS'
#!/usr/bin/env bash
set -Eeuo pipefail
inst="${1:?usage: qwen4-serve <server name>}"
set -a
source /etc/qwen4/common.env
source "/etc/qwen4/${inst}.env"
set +a
export LD_LIBRARY_PATH="${LLAMACPP_DIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
# Guard: every device this server names must be a Vulkan device llama.cpp lists. A card
# missing from the list means RADV did not open it, and llama.cpp would use the CPU.
listed="$("${LLAMACPP_DIR}/llama-server" --list-devices 2>/dev/null || true)"
for d in ${DEVICES//,/ }; do
  if ! grep -qE "^[[:space:]]*${d}:" <<<"${listed}"; then
    echo "FATAL: llama.cpp does not list ${d}; is the card passed in? (ds41-host.sh take 130)" >&2
    printf '%s\n' "${listed}" >&2
    exit 1
  fi
done
mmproj_offload=--mmproj-offload
[[ ${MMPROJ_OFFLOAD} == off ]] && mmproj_offload=--no-mmproj-offload
read -ra extra <<<"${EXTRA_ARGS:-}"
exec "${LLAMACPP_DIR}/llama-server" \
  --model "${MODEL_PATH}" \
  --mmproj "${MMPROJ_PATH}" "${mmproj_offload}" \
  --image-max-tokens 8192 \
  --device "${DEVICES}" \
  --split-mode "${SPLIT_MODE}" \
  --n-gpu-layers 99 \
  --fit off \
  --ctx-size "$(( CTX_PER_SLOT * PARALLEL ))" \
  --parallel "${PARALLEL}" \
  --no-kv-unified \
  --cache-type-k "${KV_TYPE}" \
  --cache-type-v "${KV_TYPE}" \
  --flash-attn on \
  --batch-size 4096 \
  --ubatch-size 1024 \
  --jinja \
  --reasoning-format deepseek \
  --metrics \
  --alias "${MODEL_ALIAS}" \
  --host 0.0.0.0 \
  --port "${PORT}" \
  "${extra[@]}"
EOS
chmod 755 /usr/local/bin/qwen4-serve

cat >/usr/local/bin/qwen4-wait-health <<'EOS'
#!/usr/bin/env bash
set -Eeuo pipefail
port="$(. "/etc/qwen4/${1:?usage: qwen4-wait-health <server name>}.env"; echo "${PORT}")"
for _ in $(seq 1 180); do
  curl -fsS "http://127.0.0.1:${port}/health" >/dev/null 2>&1 && exit 0
  systemctl is-failed --quiet "qwen4@$1" && break
  sleep 2
done
echo "qwen4@$1 is not healthy on :${port}; journalctl -u qwen4@$1" >&2
exit 1
EOS
chmod 755 /usr/local/bin/qwen4-wait-health

# 6. A layout is a set of servers; the chosen one starts at boot, the others stay off.
cat >/usr/local/bin/qwen4-layout <<'EOS'
#!/usr/bin/env bash
set -Eeuo pipefail
case "${1:-}" in
  split) want=(split) ;;
  tensor) want=(tensor) ;;
  pair) want=(gpu1 gpu2) ;;
  off) want=() ;;
  *) echo "usage: qwen4-layout <split|tensor|pair|off>" >&2; exit 2 ;;
esac
for s in split tensor gpu1 gpu2; do systemctl disable --now "qwen4@${s}" 2>/dev/null || true; done
for s in "${want[@]}"; do systemctl enable --now "qwen4@${s}"; done
for s in "${want[@]}"; do /usr/local/bin/qwen4-wait-health "${s}"; done
EOS
chmod 755 /usr/local/bin/qwen4-layout

cat >/etc/systemd/system/qwen4@.service <<'UNIT'
[Unit]
Description=llama.cpp llama-server, Qwen4-35B-A3B, server %i
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=llamacpp
Group=llamacpp
Environment=HOME=/home/llamacpp
ExecStart=/usr/local/bin/qwen4-serve %i
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
# RADV only, so llama.cpp cannot pick llvmpipe's software Vulkan device.
radv_icd=""
for f in /usr/share/vulkan/icd.d/radeon_icd*.json; do [[ -e ${f} ]] && { radv_icd="${f}"; break; }; done
if [[ -n ${radv_icd} ]]; then
  install -d /etc/systemd/system/qwen4@.service.d
  printf '[Service]\nEnvironment=VK_ICD_FILENAMES=%s\n' "${radv_icd}" \
    >/etc/systemd/system/qwen4@.service.d/vulkan.conf
fi
systemctl daemon-reload
CONTAINER_SCRIPT
}

print_summary() {
  local ip
  ip="$(run_in_container hostname -I 2>/dev/null | awk '{print $1}' || true)"
  log "Done"
  cat <<EOF
CT ${VMID} (${LXC_HOSTNAME}) at ${ip:-<dhcp>}: llama.cpp ${LLAMACPP_RELEASE_TAG} (Vulkan), no card yet.
Model: ${MODEL_REPO}@${MODEL_REVISION:0:12} ${MODEL_SHARD} + ${MMPROJ_FILE}, served as "${MODEL_ALIAS}"
Next, on the host:  ../ds41/ds41-host.sh take ${VMID}
Then:               pct exec ${VMID} -- /usr/local/bin/qwen4-layout split    # http://${ip:-<ip>}:1234/v1
EOF
}

main() {
  if [[ ${1:-} == -h || ${1:-} == --help ]]; then usage; exit 0; fi
  require_root
  require_command pct
  require_command pveam
  require_command curl
  prepare_host_dirs
  download_model
  resolve_template
  download_template_if_missing
  create_container
  configure_container
  start_container
  install_stack
  print_summary
}

main "$@"
