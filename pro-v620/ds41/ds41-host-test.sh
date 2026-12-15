#!/usr/bin/env bash
# Mocked transition test for ds41-host.sh. Runs anywhere, touches no real host.
#
# Drives the real script against a mocked `pct`/`systemctl` and checks, after each step and
# after a simulated reboot, that one container at most holds the cards: both for CT 125,
# CT 126 (llama.cpp), CT 128 and CT 130 (Qwen4, Vulkan), GPU 2 alone for CT 127, with GPU 1's
# DRM nodes denied. It also checks
# that only the card holder starts at boot, that the watchdog map names the holder on each
# card it holds and nothing on an idle GPU 1, that `take 125` on the live two-card setup
# changes nothing, and that nothing acts on CT 120 or CT 123, which were removed on
# 2026-12-07 and 2026-12-03. Same approach as ../glm53-flash/ct123-test-host-test.sh.
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/ds41-host.sh"
GPU1=0000:03:00.0
GPU2=0000:83:00.0
fails=0
ok()  { echo "    ✅ $*"; }
bad() { echo "    🔴 $*"; fails=$((fails + 1)); }

# ---------------------------------------------------------------- mock host
new_host() {
  # The physical path: readlink -f resolves /var to /private/var on macOS.
  T="$(cd "$(mktemp -d)" && pwd -P)"; export T
  mkdir -p "$T/lxc" "$T/bin" "$T/state" "$T/dri"
  printf 'memory: 8192\nonboot: 1\n' >"$T/lxc/121.conf"
  for ct in 125 126 127 128 130; do printf 'memory: 65536\nonboot: 0\n' >"$T/lxc/$ct.conf"; done
  echo running >"$T/status.121"
  echo running >"$T/status.125"; echo stopped >"$T/status.126"; echo stopped >"$T/status.127"
  echo stopped >"$T/status.128"; echo stopped >"$T/status.130"
  # No container holds a card yet, so the map is empty.
  echo "GPU_SERVICE_MAP=" >"$T/wd.env"
  echo 'MemTotal:       528014336 kB' >"$T/meminfo"   # 515,639 MiB, as pve
  # by-path links resolve to the real node names, as udev's do
  : >"$T/dri/renderD128"; : >"$T/dri/card1"; : >"$T/dri/renderD129"; : >"$T/dri/card2"
  ln -s renderD128 "$T/dri/pci-${GPU2}-render"; ln -s card1 "$T/dri/pci-${GPU2}-card"
  ln -s renderD129 "$T/dri/pci-${GPU1}-render"; ln -s card2 "$T/dri/pci-${GPU1}-card"
  : >"$T/kfd"
  # The mock nodes are files, read as character devices with the minors their names give.
  cat >"$T/bin/stat" <<'EOF'
#!/usr/bin/env bash
[ "$1" = -L ] && shift
fmt="$2"; f="$3"
case "$f" in "$T"/dri/* | "$T"/kfd) ;; *) echo "mock stat: unexpected $*" >&2; exit 1 ;; esac
[ -e "$f" ] || exit 1
name="$(basename "$(readlink "$f" || echo "$f")")"
case "$fmt" in
  %F) echo "character special file" ;;
  %T) printf '%x\n' "${name//[!0-9]/}" ;;
esac
EOF
  printf '#!/usr/bin/env bash\necho 0\n' >"$T/bin/id"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/sleep"
  printf '#!/usr/bin/env bash\necho "$*" >>"$T/systemctl.log"\n' >"$T/bin/systemctl"
  printf '#!/usr/bin/env bash\necho "VMID NAME STATUS"\n' >"$T/bin/qm"
  # GNU `sed -i` on the host; BSD/macOS needs `-i ''`.
  cat >"$T/bin/sed" <<'EOF'
#!/usr/bin/env bash
for c in /usr/bin/sed /bin/sed; do [ -x "$c" ] && { REAL="$c"; break; }; done
if [ "${1:-}" = "-i" ]; then
  shift
  if "$REAL" --version >/dev/null 2>&1; then exec "$REAL" -i "$@"; else exec "$REAL" -i '' "$@"; fi
fi
exec "$REAL" "$@"
EOF
  cat >"$T/bin/pct" <<'PCT'
#!/usr/bin/env bash
set -u
echo "$*" >>"$T/pct.log"
sub="$1"; shift
case "$sub" in
  list) echo "VMID Status Lock Name"
        for f in "$T"/status.*; do echo "${f##*.} $(cat "$f") ct"; done ;;
  status) [ -f "$T/status.$1" ] || { echo "CT $1 does not exist" >&2; exit 2; }
          echo "status: $(cat "$T/status.$1")" ;;
  config) cat "$T/lxc/$1.conf" ;;
  shutdown|stop) echo stopped >"$T/status.$1" ;;
  start)  [ "$(cat "$T/status.$1")" = stopped ] || { echo "CT $1 already running" >&2; exit 1; }
          echo running >"$T/status.$1" ;;
  set)
    vm="$1"; shift
    while [ $# -gt 0 ]; do
      k="${1#--}"
      if [ "$k" = delete ]; then
        for d in ${2//,/ }; do grep -v "^$d: " "$T/lxc/$vm.conf" >"$T/c.new"; cat "$T/c.new" >"$T/lxc/$vm.conf"; done
      else
        grep -v "^$k: " "$T/lxc/$vm.conf" >"$T/c.new"; printf '%s: %s\n' "$k" "$2" >>"$T/c.new"
        cat "$T/c.new" >"$T/lxc/$vm.conf"
      fi
      shift 2
    done ;;
  exec)
    vm="$1"; shift; [ "${1:-}" = -- ] && shift
    [ "$(cat "$T/status.$vm")" = running ] || { echo "CT $vm is not running" >&2; exit 1; }
    c="$T/lxc/$vm.conf"
    case "$*" in
      "getent group render") echo "render:x:993:agent" ;;
      "getent group video") echo "video:x:44:agent" ;;
      *rocminfo*)
        gfx="  Name:                    gfx1030"
        # MOCK_ROCM_GPUS forces the count ROCm lists.
        if [ -n "${MOCK_ROCM_GPUS:-}" ]; then
          for _ in $(seq 1 "$MOCK_ROCM_GPUS"); do echo "$gfx"; done; exit 0
        fi
        # KFD lists GPU 2 when it is passed in, and GPU 1 unless its render node is denied.
        # ROCm then fails with no device unless GPU 1's render node is passed in too.
        grep -qE '^dev[0-9]+: /dev/dri/renderD128,' "$c" || exit 0
        if ! grep -q '^lxc.cgroup2.devices.deny: c 226:129 rwm$' "$c"; then
          if ! grep -qE '^dev[0-9]+: /dev/dri/renderD129,' "$c"; then
            echo "Failed to set mem policy for GPU" >&2; exit 1
          fi
          echo "$gfx"
        fi
        echo "$gfx" ;;
      *vulkaninfo*)
        # MOCK_VK_GPUS forces the count; otherwise one discrete GPU per render node passed in.
        n="${MOCK_VK_GPUS:-$(grep -cE '^dev[0-9]+: /dev/dri/renderD' "$c")}"
        for _ in $(seq 1 "$n"); do echo "    deviceType = PHYSICAL_DEVICE_TYPE_DISCRETE_GPU"; done ;;
      *) : ;;
    esac ;;
  *) : ;;
esac
PCT
  chmod +x "$T/bin"/*
}
run() {  # <args...>
  PATH="$T/bin:$PATH" LXC_CONF_DIR="$T/lxc" STATE_DIR="$T/state" WATCHDOG_ENV="$T/wd.env" \
    DRI_BY_PATH="$T/dri" KFD_NODE="$T/kfd" MEMINFO="$T/meminfo" "$SCRIPT" "$@" >>"$T/out.log" 2>&1
}
tail_log() { echo "--- tail of out.log ---"; tail -12 "$T/out.log" | sed 's/^/      /'; }
onboot() { awk -F': ' '$1 == "onboot" {print $2}' "$T/lxc/$1.conf"; }
memory() { awk -F': ' '$1 == "memory" {print $2}' "$T/lxc/$1.conf"; }
map() { grep '^GPU_SERVICE_MAP=' "$T/wd.env" | cut -d= -f2-; }
devs() { grep -E '^dev[0-9]+: ' "$T/lxc/$1.conf"; }  # <ct>
denies() { grep '^lxc.cgroup2.devices.deny: c 226:' "$T/lxc/$1.conf"; }  # <ct>
holders() {  # <render node>: the containers whose config passes it through
  local ct
  for ct in 125 126 127 128 130; do
    grep -qE "^dev[0-9]+: /dev/dri/$1," "$T/lxc/$ct.conf" && printf '%s ' "$ct"
  done
}
autostart() {  # the containers among CT 125-128 and CT 130 that start at boot
  local ct
  for ct in 125 126 127 128 130; do [ "$(onboot "$ct")" = 1 ] && printf '%s ' "$ct"; done
}
# The entries of a one-card container, and of a two-card one: GPU 2's nodes, then GPU 1's.
one_card_devs() {
  printf 'dev0: %s/kfd,gid=993,mode=0660\ndev1: /dev/dri/renderD128,gid=993,mode=0660\n' "$T"
  printf 'dev2: /dev/dri/card1,gid=44,mode=0660\n'
}
two_card_devs() {
  one_card_devs
  printf 'dev3: /dev/dri/renderD129,gid=993,mode=0660\ndev4: /dev/dri/card2,gid=44,mode=0660\n'
}
gpu1_denies() { printf 'lxc.cgroup2.devices.deny: c 226:129 rwm\nlxc.cgroup2.devices.deny: c 226:2 rwm\n'; }
live_125_conf() {  # CT 125 as on the host since 2026-12-07, 11:33 ET: both cards, no deny rules
  printf 'arch: amd64\ncores: 48\n'
  two_card_devs
  printf 'hostname: ds41-strata\nmemory: 491063\nmp0: /mnt/models/store,mp=/models,ro=1\n'
  printf 'onboot: 1\nswap: 0\nunprivileged: 1\nlxc.cgroup2.cpuset.cpus: 8-31,40-63\n'
  printf 'lxc.prlimit.memlock: unlimited\n'
}

owns() {  # <ct> [GPU 1 map entry]: <ct> alone holds its cards, alone autostarts; the map follows
  local ct="$1" gpu1="${2:-}" other
  if grep -qE '(^| )12[03]( |$)' "$T/pct.log"; then bad "pct was run on CT 120 or CT 123"; else ok "nothing acts on CT 120 or CT 123"; fi
  if [ "$(holders renderD128)" = "$ct " ]; then ok "only CT $ct holds GPU 2"; else bad "GPU 2 holders: $(holders renderD128)"; fi
  if [ "$(autostart)" = "$ct " ]; then ok "only CT $ct starts at boot"; else bad "autostart: $(autostart)"; fi
  if [ "$ct" != 127 ]; then   # (the two-card containers: all but CT 127)
    if [ "$(holders renderD129)" = "$ct " ]; then ok "only CT $ct holds GPU 1"; else bad "GPU 1 holders: $(holders renderD129)"; fi
    if [ "$(devs "$ct")" = "$(two_card_devs)" ]; then ok "CT $ct: /dev/kfd, then GPU 2's and GPU 1's nodes at their real names"
    else bad "CT $ct entries: $(devs "$ct" | paste -sd' ' -)"; fi
    if [ -z "$(denies "$ct")" ]; then ok "CT $ct has no deny rules"; else bad "CT $ct denies: $(denies "$ct" | paste -sd' ' -)"; fi
    if [ "$(map)" = "${GPU1}=${ct}:@container,${GPU2}=${ct}:@container" ]; then ok "watchdog: both cards -> CT $ct"
    else bad "map is $(map)"; fi
  else
    if [ -z "$(holders renderD129)" ]; then ok "nothing holds GPU 1"; else bad "GPU 1 holders: $(holders renderD129)"; fi
    if [ "$(devs "$ct")" = "$(one_card_devs)" ]; then ok "CT $ct: /dev/kfd and GPU 2's nodes"
    else bad "CT $ct entries: $(devs "$ct" | paste -sd' ' -)"; fi
    if [ "$(denies "$ct")" = "$(gpu1_denies)" ]; then ok "CT $ct denies GPU 1's nodes"
    else bad "CT $ct denies: $(denies "$ct" | paste -sd' ' -)"; fi
    if [ "$(map)" = "${gpu1:+${gpu1},}${GPU2}=${ct}:@container" ]; then ok "watchdog: GPU 2 -> CT $ct, GPU 1 ${gpu1:-unmapped}"
    else bad "map is $(map)"; fi
  fi
  for other in 125 126 127 128 130; do
    [ "$other" = "$ct" ] && continue
    if [ "$(cat "$T/status.$other")/$(memory "$other")" = stopped/65536 ] && [ -z "$(devs "$other")" ] \
      && [ -z "$(denies "$other")" ]; then
      ok "CT $other released: stopped, 64 GiB, no GPU entries, no deny rules"
    else
      bad "CT $other: $(cat "$T/status.$other"), $(memory "$other") MiB, $(devs "$other" | wc -l | tr -d ' ') GPU entries, $(denies "$other" | wc -l | tr -d ' ') deny rules"
    fi
  done
}
memory_is() {  # <ct>: what the running guests leave (515,639 - 8,192 for CT 121 - 16,384)
  if [ "$(memory "$1")" = 491063 ]; then ok "CT $1 memory 491,063 MiB"; else bad "CT $1 memory $(memory "$1")"; fi
}
running() {  # <ct>
  if [ "$(cat "$T/status.$1")" = running ]; then ok "CT $1 running"; else bad "CT $1 is $(cat "$T/status.$1")"; fi
}

# ---------------------------------------------------------------- scenarios
echo "=== 1. take 125 while no container holds a card: both cards ==="
new_host
if run take 125; then ok "take 125 succeeded: ROCm lists 2 GPUs"; else bad "take 125 exited non-zero"; tail_log; fi
owns 125
memory_is 125
: >"$T/out.log"; run status
if grep -q '^--- CT 125: running, onboot=1, memory=491063 MiB, cards: GPU 2 + GPU 1 ---$' "$T/out.log" \
  && grep -qE "^  GPU 1 ${GPU1}  held by CT 125  watchdog 125:@container " "$T/out.log" \
  && grep -qE "^  GPU 2 ${GPU2}  held by CT 125  watchdog 125:@container " "$T/out.log"; then
  ok "status shows both cards held by CT 125 and mapped to it"
else
  bad "status does not show the two-card state"; tail_log
fi

echo "=== 2. take 127 releases the two-card CT 125: GPU 2 only, GPU 1 idle ==="
if run take 127; then ok "take 127 succeeded: ROCm lists 1 GPU"; else bad "take 127 exited non-zero"; tail_log; fi
owns 127
running 127
memory_is 127

echo "=== 3. simulated host reboot: only the owner comes back ==="
for ct in 125 126 127 128 130; do
  echo stopped >"$T/status.$ct"
  [ "$(onboot "$ct")" = 1 ] && echo running >"$T/status.$ct"
done
up=""; for ct in 125 126 127 128 130; do [ "$(cat "$T/status.$ct")" = running ] && up+="$ct "; done
if [ "$up" = "127 " ]; then ok "only CT 127 runs after the reboot"; else bad "running after reboot: $up"; fi

echo "=== 3b. take 126 from the one-card CT 127: both cards to CT 126 (llama.cpp) ==="
if run take 126; then ok "take 126 succeeded: ROCm lists 2 GPUs"; else bad "take 126 exited non-zero"; tail_log; fi
owns 126
running 126
memory_is 126

echo "=== 3c. take 128 from the two-card CT 126: both cards to CT 128 ==="
if run take 128; then ok "take 128 succeeded: ROCm lists 2 GPUs"; else bad "take 128 exited non-zero"; tail_log; fi
owns 128
running 128
memory_is 128

echo "=== 3d. take 125 ends the A/B run: both cards from CT 128 back to CT 125 ==="
if run take 125; then ok "take 125 succeeded"; else bad "take 125 exited non-zero"; tail_log; fi
owns 125
running 125
memory_is 125
rm -rf "$T"

echo "=== 4. take 125 on the live two-card setup changes nothing ==="
new_host
live_125_conf >"$T/lxc/125.conf"
echo "GPU_SERVICE_MAP=${GPU1}=125:@container,${GPU2}=125:@container" >"$T/wd.env"
cp -R "$T/lxc" "$T/lxc.before"; cp "$T/wd.env" "$T/wd.before"
if run take 125; then ok "take 125 succeeded"; else bad "take 125 exited non-zero"; tail_log; fi
owns 125
if diff -r "$T/lxc.before" "$T/lxc" >/dev/null && diff -q "$T/wd.before" "$T/wd.env" >/dev/null; then
  ok "configs and map unchanged"
else
  bad "take 125 changed the host: $(diff -r "$T/lxc.before" "$T/lxc" | grep '^[<>]' | paste -sd' ' -)"
fi
if grep -qE '^(set|shutdown|stop|start) ' "$T/pct.log"; then bad "pct changed something: $(grep -E '^(set|shutdown|stop|start) ' "$T/pct.log" | paste -sd';' -)"
else ok "no pct set, stop or start: CT 125 kept running"; fi
if [ -s "$T/systemctl.log" ]; then bad "systemctl: $(cat "$T/systemctl.log")"; else ok "watchdog not restarted"; fi
running 125
rm -rf "$T"

echo "=== 5. take 127 releases the live two-card CT 125: GPU 2 only ==="
new_host
live_125_conf >"$T/lxc/125.conf"
echo "GPU_SERVICE_MAP=${GPU1}=125:@container,${GPU2}=125:@container" >"$T/wd.env"
if run take 127; then ok "take 127 succeeded: ROCm lists 1 GPU"; else bad "take 127 exited non-zero"; tail_log; fi
owns 127
running 127
if [ "$(onboot 125)" = 0 ]; then ok "CT 125 autostart off"; else bad "CT 125 onboot $(onboot 125)"; fi
rm -rf "$T"

echo "=== 6. take 125 from the one-card setup before 2026-12-07, CT 126 also holding GPU 2 ==="
new_host
{ printf 'memory: 466487\nonboot: 1\n'; one_card_devs; gpu1_denies; } >"$T/lxc/125.conf"
{ printf 'memory: 466487\nonboot: 0\n'; one_card_devs; gpu1_denies; } >"$T/lxc/126.conf"
echo "GPU_SERVICE_MAP=${GPU2}=125:@container" >"$T/wd.env"
echo 1 >"$T/state/123.onboot.before-take"
echo "${GPU1}=120:llamacpp,${GPU2}=123:llamacpp-qwen38fn" >"$T/state/watchdog-map.before-take"
if run take 125; then ok "take 125 succeeded"; else bad "take 125 exited non-zero"; tail_log; fi
owns 125
memory_is 125
running 125
if grep -qE '^(shutdown|stop) 125' "$T/pct.log" && grep -q '^start 125' "$T/pct.log"; then
  ok "CT 125 restarted to apply its new entries"
else
  bad "CT 125 was not restarted"
fi
if [ "$(grep -c 'restart gpu-thermal-watchdog' "$T/systemctl.log")" = 1 ]; then ok "watchdog restarted once"
else bad "systemctl: $(paste -sd';' - <"$T/systemctl.log")"; fi
rm -rf "$T"

echo "=== 7. take fails when ROCm lists the wrong number of GPUs ==="
new_host
if MOCK_ROCM_GPUS=1 run take 125; then bad "take 125 accepted one GPU"; else ok "take 125 refused one GPU"; fi
if MOCK_ROCM_GPUS=1 run take 126; then bad "take 126 accepted one GPU"; else ok "take 126 refused one GPU"; fi
if MOCK_ROCM_GPUS=2 run take 127; then bad "take 127 accepted two GPUs"; else ok "take 127 refused two GPUs"; fi
if MOCK_ROCM_GPUS=1 run take 128; then bad "take 128 accepted one GPU"; else ok "take 128 refused one GPU"; fi
rm -rf "$T"

echo "=== 8. refusals change nothing ==="
new_host
live_125_conf >"$T/lxc/125.conf"
echo "GPU_SERVICE_MAP=${GPU1}=125:@container,${GPU2}=125:@container" >"$T/wd.env"
cp -R "$T/lxc" "$T/lxc.before"; cp "$T/wd.env" "$T/wd.before"
if run take 124; then bad "accepted CT 124"; else ok "refused CT 124"; fi
if run take; then bad "accepted no target"; else ok "refused no target"; fi
if run restore; then bad "accepted restore"; else ok "refused restore, which gave GPU 2 back to CT 123"; fi
# A rebuilt CT 120 that mounts GPU 2.
echo "lxc.mount.entry: /dev/dri/by-path/pci-${GPU2}-render dev/dri/renderD128 none bind,optional,create=file" >"$T/lxc/120.conf"
cp "$T/lxc/120.conf" "$T/lxc.before/120.conf"
if run take 126; then bad "took GPU 2 while a rebuilt CT 120 held it"; else ok "take 126 refused while a rebuilt CT 120 holds GPU 2"; fi
if run take 125; then bad "took GPU 2 while a rebuilt CT 120 held it"; else ok "take 125 refused while a rebuilt CT 120 holds GPU 2"; fi
# A rebuilt CT 120 that mounts GPU 1.
echo "lxc.mount.entry: /dev/dri/by-path/pci-${GPU1}-render dev/dri/renderD129 none bind,optional,create=file" >"$T/lxc/120.conf"
cp "$T/lxc/120.conf" "$T/lxc.before/120.conf"
if run take 125; then bad "took GPU 1 while a rebuilt CT 120 held it"; else ok "take 125 refused while a rebuilt CT 120 holds GPU 1"; fi
if run take 126; then bad "took GPU 1 while a rebuilt CT 120 held it"; else ok "take 126 refused while a rebuilt CT 120 holds GPU 1"; fi
if diff -r "$T/lxc.before" "$T/lxc" >/dev/null && diff -q "$T/wd.before" "$T/wd.env" >/dev/null; then
  ok "configs and map untouched"
else
  bad "a refusal changed the host"
fi
if [ -s "$T/systemctl.log" ]; then bad "systemctl: $(cat "$T/systemctl.log")"; else ok "watchdog not restarted"; fi
rm -rf "$T"

echo "=== 9. take 127 beside a rebuilt CT 120 on GPU 1 keeps CT 120's map entry ==="
new_host
echo "lxc.mount.entry: /dev/dri/by-path/pci-${GPU1}-render dev/dri/renderD129 none bind,optional,create=file" >"$T/lxc/120.conf"
echo "GPU_SERVICE_MAP=${GPU1}=120:llamacpp" >"$T/wd.env"
if run take 127; then ok "take 127 succeeded"; else bad "take 127 exited non-zero"; tail_log; fi
owns 127 "${GPU1}=120:llamacpp"
rm -rf "$T"

echo "=== 10. take 130 from the live two-card CT 125: both cards to CT 130 (Vulkan) ==="
new_host
live_125_conf >"$T/lxc/125.conf"
echo "GPU_SERVICE_MAP=${GPU1}=125:@container,${GPU2}=125:@container" >"$T/wd.env"
if run take 130; then ok "take 130 succeeded: Vulkan lists 2 GPUs"; else bad "take 130 exited non-zero"; tail_log; fi
owns 130
running 130
memory_is 130
if grep -q 'vulkaninfo' "$T/pct.log" && ! grep -q 'rocminfo' "$T/pct.log"; then ok "CT 130 checked with Vulkan, not ROCm"
else bad "device check: $(grep -oE 'vulkaninfo|rocminfo' "$T/pct.log" | sort -u | paste -sd' ' -)"; fi
: >"$T/out.log"; run status
if grep -q '^  Vulkan lists 2 GPU(s)$' "$T/out.log"; then ok "status: Vulkan lists 2 GPU(s)"; else bad "status does not show Vulkan's count"; tail_log; fi

echo "=== 11. take 125 gives both cards back from CT 130 ==="
if run take 125; then ok "take 125 succeeded"; else bad "take 125 exited non-zero"; tail_log; fi
owns 125
running 125
rm -rf "$T"

echo "=== 12. take 130 fails when Vulkan lists one GPU ==="
new_host
if MOCK_VK_GPUS=1 run take 130; then bad "take 130 accepted one GPU"; else ok "take 130 refused one GPU"; fi
rm -rf "$T"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASSED"; else echo "${fails} FAILED"; exit 1; fi
