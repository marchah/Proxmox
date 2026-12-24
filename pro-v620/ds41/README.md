# DeepSeek-V4.1-Flash and NemoChonk containers (CT 125-128)

Four unprivileged LXCs, created for DeepSeek-V4.1-Flash engines on the V620s. One of them holds
the cards at a time. CT 125 serves [NemoChonk-Nano-95B-A7B](#serving-nemochonk-ct-125) on
llama.cpp since 2026-12-21. It served DeepSeek-V4.1-Flash from 2026-10-31 until then, and that
service is kept, disabled. It has held both cards, GPU 2 (`0000:83:00.0`) and GPU 1
(`0000:03:00.0`), since 2026-12-07, apart from 2026-12-09 to
2026-12-12, when CT 130 ([../qwen4/](../qwen4/README.md)) held them. CT 126 and CT 128 take both
cards, and CT 127 GPU 2 alone, only for A/B runs; they are stopped otherwise. CT 125's DeepSeek engine is upstream
[Strata](https://github.com/Niko1221/Strata)'s `strata-dsv41` with the gfx1030 patches of the
private fork [marchah/strata-v620](https://github.com/marchah/strata-v620). Upstream removed the
DeepSeek engine in 0.2.14 (2026-11-11), so the fork stays on `9b7a1d84f`, the last upstream commit
that has it, and upstream releases no longer apply to it. That repository
holds the builds, the serving settings, the measurements and the host scripts for runs:
`docs/V620-BASELINE.md` and `tools/v620/`. This directory creates the containers and moves
the cards between them.

CT 125 and CT 126 were created on 2026-10-27 to compare upstream Strata's engine with
llama.cpp on the same file (strata-ds41 #211). The strata-ds41 fork and its development
container, CT 124, were retired on 2026-11-02. CT 127 was created on 2026-11-17 to compare
[Project Maya](https://github.com/mw00/project-maya)'s DeepSeek engine, which Strata's was
ported from, with CT 125 on the same file. CT 128 runs a newer Maya release on both cards, to
compare with CT 125 on two cards. CT 126 and CT 127 were destroyed on 2026-12-08. CT 126 was
created again on 2026-12-14, with Mesa's RADV beside ROCm, to compare llama.cpp on both cards,
HIP and Vulkan, with CT 125 (strata-v620's baseline, "llama.cpp on two cards"). Its provisioner
and `install-maya.sh` create CT 127 again.

| CT | Hostname | Runs | Guest firewall |
| --- | --- | --- | --- |
| 125 | `ds41-strata` | `nemochonk-llama.service`: llama.cpp with NemoChonk on both cards, 144K context, OpenAI-compatible API on `:1234`, no API key. Disabled: `strata-deepseek.service`, Strata's server (`serve/server.py`) with `strata-dsv41` on both cards, 1214's UD-Q4_K_XL (since 2026-12-17) with the DSpark drafter and the vision tower, 256K context, on the same port | None: it serves the LAN |
| 126 | `ds41-llama` | llama.cpp on both cards, its HIP and Vulkan builds, the comparison engine; started only for a run, its server a transient unit of strata-v620's harness on `:1234` | SSH in from the LAN; out, DNS to the router and the internet |
| 127 | `ds41-maya` | Destroyed on 2026-12-08. Was Project Maya's `maya-ds4` (v1.1.65) on UD-Q4_K_XL on GPU 2, `maya-deepseek.service` (disabled) on `:1234` | the same as CT 126 |
| 128 | `ds41-maya2` | Project Maya's `maya-ds4` (v1.2.5) on UD-Q4_K_XL on both cards (`--tp 2`), `maya-deepseek.service` (disabled) on `:1234`; started only for a run | the same as CT 126 |

The guest rules apply only while the datacenter firewall is on, and it stays off.

## Create

On the Proxmox host, as root:

```bash
./create-lxc-ds41-engine.sh strata   # CT 125
./create-lxc-ds41-engine.sh llama    # CT 126
./create-lxc-ds41-engine.sh maya     # CT 127
./install-maya.sh                    # CT 127: Maya, its pack, drafter and config
./create-lxc-ds41-engine.sh maya2    # CT 128
VMID=128 ./install-maya.sh           # CT 128: the same, Maya v1.2.5 on both cards
./ds41-host.sh take 125              # both cards, its memory and autostart
```

| Setting | Value |
| --- | --- |
| Template | The newest build of Ubuntu 24.04's standard template (`UBUNTU_RELEASE`) |
| ROCm | The newest `amdrocm-core-dev<series>-gfx1030` in AMD's repository, from the path for the container's Ubuntu release; under `/opt/rocm/core-<series>`, on every login's paths. A re-run keeps the newest series a container has; a newer series installs beside it by hand (`apt-get install amdrocm-core-dev<series>-gfx1030`). |
| Vulkan | CT 126 only (`VULKAN=1`, its default): Mesa's RADV from the kisak PPA, as CT 130 has it, and ggml's Vulkan build tools (`glslc`, `libvulkan-dev`, `spirv-headers`) |
| CPUs | `lxc.cgroup2.cpuset.cpus: 8-31,40-63` (cores 8-31 and their SMT siblings), `cores: 48`, the same set in all four. Strata's engine pins one thread per physical core. Other guests, such as CT 121, keep cores 0-7: Proxmox's balancer moves `cores` guests off the CPUs of a running container with its own cpuset. |
| Memory | 64 GiB without a card; `take` raises it (see below); swap 0 |
| Disk | 100 GB on `local-lvm` |
| Mounts | `/models` (the model store, read-only), `/models-dev` (`/mnt/models/store/dev`, writable), `/owner-telemetry` (`/mnt/ds41-telemetry`, read-only) |
| Limits | `lxc.prlimit.memlock: unlimited`: the engines page-lock host memory |
| User | `agent`, passwordless sudo inside the container, groups `video` and `render`; key-only SSH with another engine container's authorized keys plus `AGENT_SSH_PUBKEY`. No GitHub credentials: results come back through `/models-dev`. |
| MAC | `BC:24:11:C0:DE:` and the VMID's last two digits (`:25` to `:28`); `:25` and `:26` are reserved on the router |

`/mnt/ds41-telemetry` is a host tmpfs, where a start gate publishes host telemetry to the
container. The provisioner refuses to run without it; `/etc/fstab` holds:

```
tmpfs /mnt/ds41-telemetry tmpfs size=64m,mode=0755,nosuid,nodev,noexec,x-systemd.before=pve-guests.service 0 0
```

`dpkg -l 'amdrocm-core-dev*'` in a container shows its ROCm series. Both of CT 125's engines use ROCm 10.2,
from `/opt/rocm/core-10.2`, and CT 126, created again on 2026-12-14, has 10.2.0-2 only, the same
series. Builds carry their series as `DT_RPATH`, because the series share sonames, so a build
runs on the series it was built for whatever the shell names (strata-v620's baseline, "ROCm
10.1", has the measurements of 10.1 against 10.0). CT 126's RADV is Mesa 26.3.2 from the kisak
PPA.

Strata's builds and CT 125's `strata-deepseek.service` come from strata-v620 (`tools/v620/build-strata.sh`,
`build-llama.sh`, `build-tree.sh`, `serving.env`). Without GitHub credentials, engine commits
come in as `git bundle`s (`build-tree.sh`). The Strata server config lives in CT 125 only, in
`/home/agent/strata-serve/deepseek41.json`; strata-v620's baseline, "Serving on one V620
(CT 125, from 2026-10-31)", records how it was set up; the config adds `--gpus 0,1`
since 2026-12-07, `"idle_unload_s": 1800` since 2026-12-13, `trusted_origins` and
`cors_origins` since 2026-12-14, and 1214's pack and tokenizer since 2026-12-17.

## Serving NemoChonk (CT 125)

Since 2026-12-21 CT 125 serves NemoChonk-Nano-95B-A7B-Preview with `nemochonk-llama.service`,
under the model name `nemochonk-nano`. [`nemochonk-llama.service`](nemochonk-llama.service)
is a copy of the unit installed in CT 125, with every flag and the build folder it runs.
`SOURCE.txt` in that folder records the build's commits, options and checksums. The
build is llama.cpp for HIP with an open upstream change that adds `-sm tensor` for this model.

To install the unit or a change to it:

1. Disable `strata-deepseek` if it is enabled
   ([switching](#switching-between-nemochonk-and-deepseek)): both services use port 1234 and both
   cards.
2. Check that the [model files](#model-files) and the build folder the unit names are there. No
   script here downloads the model files. [`build-nemochonk-llama.sh`](build-nemochonk-llama.sh),
   run in CT 125 as `agent`, builds that llama.cpp from its pinned commits and installs it in
   `/opt`.
3. On the Proxmox host, from this directory (the restart drops the running request and the cached
   conversations):

   ```bash
   pct push 125 nemochonk-llama.service /etc/systemd/system/nemochonk-llama.service --perms 644
   pct exec 125 -- systemctl daemon-reload
   pct exec 125 -- systemctl enable nemochonk-llama
   pct exec 125 -- systemctl restart nemochonk-llama
   ```

4. After about 15 s, `curl http://192.168.1.245:1234/health` answers `{"status":"ok"}`.

For a new build, change the commits in the script and the folder in the unit, here and in CT 125
together.

| Setting | Value |
| --- | --- |
| Weights | UD-Q4_K_XL, all layers on the GPUs, split over both cards (`-sm tensor`) |
| Context | 147,456 tokens in one slot (`-np 1`), f16 KV: a second request queues |
| Draft | The model's MTP head, Q8_0, 2 tokens (`--spec-draft-n-max 2`) |
| Micro-batch | `-ub 256`, which leaves room for long prompts next to the draft |
| Pictures | `mmproj-F16.gguf` on the CPU (`--no-mmproj-offload`): the cards have no room for it |
| Idle | `--sleep-idle-seconds 1800` |

On 2026-12-24, after a text, a tool-call and a picture request, each card held 30,379 of its
30,704 MiB of VRAM, with 14 MiB (GPU 1) and 60 MiB (GPU 2) of GTT.

**The model unloads after 30 minutes without a request**, so near-empty VRAM is not a fault:
`is_sleeping` in `http://192.168.1.245:1234/props` tells. The next request loads it, in about
15 s, and reads its whole prompt again.

The model always thinks. `reasoning_effort` takes `low`, `high` (the default) or `max`;
`medium` returns HTTP 400.

### Switching between NemoChonk and DeepSeek

Both services use both cards and port 1234, so stop and disable one before enabling the
other. In CT 125, as root, to serve DeepSeek again:

```bash
systemctl disable --now nemochonk-llama
systemctl enable --now strata-deepseek
```

`ds41-host.sh take 125` moves the cards only; the container starts whichever service is enabled.

## Serving on two GPUs

This section describes `strata-deepseek.service`, DeepSeek-V4.1-Flash on Strata's engine, as
CT 125 ran it from 2026-12-07 to 2026-12-21. It is disabled.

Its Strata config passes `--gpus 0,1`. The rest
is the one-card setup: UD-Q4_K_XL with DSpark and the vision tower, `--max-context 262144`,
ROCm 10.2, the `r102` build, `DS4_FLOW_TP=1` and `DS4_DRAFT_VRAM=192`. The engine forms one
tensor-parallel group over the two cards (`--tp 2`).

The deployment check, on 2026-12-07 after `--gpus 0,1`:

| Check | Result |
| --- | --- |
| Load | about 90 s, as a `--tp 2` group |
| Experts in VRAM | 2,040 on one card and 1,851 on the other, against 972 on one card before |
| VRAM free | 0.6 GB and 4.8 GB |
| GTT | about 14-88 MiB |
| Smoke run, not a benchmark | 15 requests, no hang. Warm, the 512-token essay decoded at 26.7 t/s and a 4.8K-token read went at 211 t/s. |
| Peak junction | 58 °C |

1214's load on 2026-12-17 matched it: about 90 s, the same experts in VRAM and VRAM free, and
14 and 80 MiB of GTT after a request. strata-v620's baseline, "DeepSeek-V4.1-Flash-1214", has
its comparison with 1017: the same speed within the spread.

After a change to the build, the model files or the engine's settings, compare a new load
with these. `./ds41-host.sh status` shows each card's holder, watchdog entry, VRAM and GTT
use; read them after a real request.

**The model unloads after 30 minutes without a request** (`"idle_unload_s": 1800`, since
2026-12-13), and the next request loads it again. That request took 139 s, the load
included; a client that gives up sooner fails it. `/v1/models` lists the model as `unloaded`
meanwhile, and each card holds 16 MiB of VRAM. By hand, on `:1234`, with no API key:

```bash
curl -X POST -H 'Content-Type: application/json' -d '{}' http://192.168.1.245:1234/unload
curl -X POST -H 'Content-Type: application/json' -d '{}' http://192.168.1.245:1234/load
```

`/unload` answers `409` while a request runs (`?wait=1` waits for it, up to 300 s); `/load`
returns once the model is loaded (125 s). A web page can do the same through `/v1/load` and
`/v1/unload` only from an origin in the config's `trusted_origins` (and `cors_origins`, for the
browser to read the answer). Both list one origin, the house's start page, for its Load and
Unload buttons; any other web page gets `403`. On 2026-12-13, idle, the host drew 134.0 W at the
wall loaded and 94.9 W unloaded (30 minutes each, Home Assistant's plug); the cards' own
sensors read 6-8 W either way. strata-v620's baseline, "Serving on two V620s", has the
measurement.

**The engine can hang at `--tp 2`.** On older builds it hung about 6 times in some 410
requests across sessions (strata-v620's `docs/V620-BASELINE.md`, "Two GPUs"). The server
detects a silent engine, writes a backtrace to `STRATA_HANG_BT` and ends the engine.

## The cards: `ds41-host.sh`

```bash
./ds41-host.sh take <125|126|127|128|130>   # that container's cards to it
./ds41-host.sh status
```

| Command | Cards | GPU 1's DRM nodes | Watchdog map | Checked |
| --- | --- | --- | --- | --- |
| `take 125`, `take 126`, `take 128` | GPU 2 and GPU 1 | passed in | both cards to `<ct>:@container` | ROCm lists 2 GPUs |
| `take 130` | GPU 2 and GPU 1 | passed in | both cards to `130:@container` | Vulkan lists 2 discrete GPUs |
| `take 127` | GPU 2 | denied | GPU 2 to `127:@container`; GPU 1 idle, no entry | ROCm lists 1 GPU |

CT 130 `qwen4` (Qwen4-35B-A3B on llama.cpp's Vulkan build, [../qwen4/](../qwen4/README.md))
shares the cards with the DeepSeek containers through this script, so one script knows every
container that can hold them. `take 130` stops CT 125; `take 125` stops CT 130.

CT 125 is the cards' default holder, so `take 125` ends an A/B run on CT 126, CT 127 or CT 128.
CT 126 and CT 128 take both cards, like CT 125 (`TWO_CARD_CTS`), so their runs compare with CT
125's two-card ones. CT 126 took GPU 2 alone before it was destroyed; those runs compare with CT
125's one-card ones. An A/B run gives CT 127 GPU 2 alone, as in its earlier runs.

`take` releases the other containers: stopped, autostart off, 64 GiB, no GPU
entries and no deny rules. It rewrites the thermal watchdog's map for the cards it hands
over; with GPU 2 alone, it drops a GPU 1 entry naming a DeepSeek container and keeps any
other, such as a rebuilt CT 120's. It then passes `/dev/kfd` and each card's render and card
nodes into the container at their real names, GPU 2's first, with the container's own
`render` and `video` group IDs. A one-card container also gets GPU 1's DRM nodes denied in its
device cgroup. `take` sets the container's memory and autostart and checks that its runtime
lists exactly its cards: ROCm, or Vulkan for CT 130 (`VULKAN_CTS`). A container that already holds its cards keeps running: on CT 125's live
setup, `take 125` changes nothing. The released containers can be started by hand for CPU
work.

Without the deny rules, KFD reports GPU 1 to a one-card container as well, and ROCm 10 fails
with `Failed to set mem policy for GPU` ([Strata README](../strata/README.md)).

The container that takes both cards is `TWO_CARD_CTS` in the script's config block, not a
`take` option: a container's engine config names the GPUs it uses, as `HIP_VISIBLE_DEVICES=0,1`
does in CT 125's `nemochonk-llama.service` and `--gpus 0,1` in its Strata config, so they change
together. To give GPU 1 to another workload, such as a rebuilt
CT 120, take 125 out of `TWO_CARD_CTS`, give CT 125 a one-card service (NemoChonk's settings
fill both cards; Strata's config without `--gpus 0,1` runs on one), then run `take 125`.

`take` keeps the lab's invariants, across a host reboot too: no two containers own a card,
only the cards' holder starts at boot, and the watchdog maps each card to the workload on it.
It refuses while a rebuilt CT 120 holds a card the container would take: GPU 2, or GPU 1 for
CT 125.

`status` shows each container's cards (`cards: GPU 2 + GPU 1`), device entries, deny rules
and the GPUs its runtime lists, then each card's holder, watchdog entry, and VRAM and GTT use.

`ds41-host-test.sh` runs `ds41-host.sh` against a mocked host.

strata-v620's `tools/v620/host/ds41-211-gate.sh`, run on pve from `/root`, gates every
full-model run: the other DeepSeek containers stopped, the watchdog mapping each card the
target holds to it, and the host memory reserves.

### Memory

`take` sets the container's limit to what the other running guests leave, after a 16 GiB
host reserve: 474,679 MiB with CT 120 (16 GiB) and CT 121 (8 GiB) running, as on
2026-11-02. Keep an engine's own memory limit below the container's.

## Model files

In the store (`/mnt/models/store/hf/`, `/models/hf/` in the containers), with the download
scripts in strata-v620's `tools/v620/host/` (each checks size and SHA-256):

| Directory | File | Use |
| --- | --- | --- |
| `deepseek-v4.1-flash-1214-ud-q4_k_xl` | Unsloth UD-Q4_K_XL with the vision tower (`mmproj-BF16.gguf`); file 8 is the checkpoint's MXFP8 Engram table from Unsloth's `engram/` folder, in place of their Q8_0 one, which `strata-dsv41` does not read (`ds41-dl-1214-engram.sh`) | CT 125's Strata service, served from 2026-12-17 to 2026-12-21 |
| `deepseek-v4.1-flash-1214-dspark` | 1214's DSpark drafter, Q8_0 | the same |
| `deepseek-v4.1-flash-1017-ud-q4_k_xl` | 1017's Unsloth UD-Q4_K_XL, with the vision tower | CT 125 until 2026-12-17; CT 126 and CT 128's runs |
| `deepseek-v4.1-flash-1017-dspark` | 1017's DSpark drafter, Q8_0 | CT 125 until 2026-12-17; CT 126 and CT 128's runs |
| `deepseek-v4.1-flash-1017-ud-iq1_s` | Unsloth UD-IQ1_S, the smallest file both engines read | quick checks |
| `deepseek-v4.1-flash-1017-ista-iq2_xs` | ISTA-DASLab IQ2_XS, 2.25 bpw | comparison |

`strata-dsv41` loads a pack that upstream's `tools/dsv41/pack_gguf.py` builds from these
files. The packs sit under `/models-dev/211-upstream-spike/`.

NemoChonk's files are in `/mnt/models/store/dev/nemochonk/gguf/` (`/models-dev/nemochonk/gguf/` in
CT 125): the weights in `UD-Q4_K_XL/`, the MTP draft and the picture encoder in `extras/`.

## Project Maya (CT 127, CT 128)

`install-maya.sh` installs [Project Maya](https://github.com/mw00/project-maya)'s DeepSeek
engine, `maya-ds4`, which Strata's `strata-dsv41` was ported from. It runs Maya's own setup
without questions: `--ds4-quant gguf-q4` (UD-Q4_K_XL, which the setup installs when asked but
no longer lists), a 262,144-token context, DSpark on. The setup reads the cards from
the kernel's KFD topology in sysfs, so it runs while CT 125 holds the cards.

`VMID` picks the container, and with it the release, the cards and the models folder:

| | CT 127 (`./install-maya.sh`) | CT 128 (`VMID=128 ./install-maya.sh`) |
| --- | --- | --- |
| Release (`MAYA_RELEASE`, `MAYA_COMMIT`) | v1.1.65, `c81fab6c9d63` | v1.2.5, `0131599a9178` |
| Cards (`GPUS`) | `--gpu 0`: one | `--gpus 0,1`: Maya's layer split, written as `--tp 2` in its config |
| ROCm | 10.1, as created on 2026-11-17 | the newest series when it is created |
| Models folder (`MODELS`) | `/models-dev/maya-ds4` | `/models-dev/maya-ds4-128`: Maya writes its pack inside it, so the two releases keep their own |

Both releases pin the same llama.cpp commit (`3cf03257`). The table below names CT 127's
paths; CT 128's are the same under its own release folder and models folder.

| Part | Where (CT 127) | Pinned by |
| --- | --- | --- |
| Maya's source, its venv and the HIP engine for gfx1030 (ROCm 10.1) | `/opt/maya-ds4/maya-v1.1.65`: `.venv/`, `build-hip/maya-ds4` | `MAYA_RELEASE`, `MAYA_COMMIT` |
| llama.cpp (ggml) at Maya's pin, which CT 125's builds also use | `/opt/maya-ds4/llama.cpp-3cf03257` | `MAYA_GGML_COMMIT`, checked against Maya's `setup.py` |
| UD-Q4_K_XL: links to the store's shards, and Maya's pack (an index: the weights stay in the shards) | `/models-dev/maya-ds4/DeepSeek-V4.1-Flash-1017-GGUF/UD-Q4_K_XL/`, its `maya-ds4/` | the store's `UD-Q4_K_XL.verified`; the shards' SHA-256 are the ones Maya's manifest pins |
| The DSpark drafter (`dspark.bin`, 8.0 GB, Maya's) and the vision tower (shard 1 of DeepSeek's checkpoint) | `.../DeepSeek-V4.1-Flash-1017-GGUF/dspark/`, `.../vision/` | Maya's manifest: size and SHA-256 |
| Config and start script | `/opt/maya-ds4/maya-v1.1.65/maya-ds4-hip.json`, `run-maya-ds4-hip.sh` | written by Maya's setup |
| Unit | `maya-deepseek.service`, disabled, on `:1234` | this directory |

- **The Engram tables.** The pack reads the file's own MXFP8 shard (202.8 GB), as Strata's
  does. Maya's setup uses it when the shard is there whole; without it, the setup downloads
  the Q6_K tables of Maya's own quants (161 GB).
- **The setup's defaults.** `--reserve-mib 3072`: the VRAM the engine leaves free, Maya's value
  for AMD, where CT 125's engine leaves about 580 MiB. `reasoning_effort: high`, and
  temperature 1.0.
- **Logs.** The engine log is `maya-ds4-hip.log` in the source folder. Run `du -sh /opt/maya-ds4
  /models-dev/maya-ds4` in CT 127 (`/models-dev/maya-ds4-128` in CT 128) for what the install takes.
- **Re-running.** Maya's setup skips what is done, so a re-run takes about a minute.

## Thermal safety

The watchdog stops a service with `pct exec <VMID> -- systemctl stop <unit>`, and the
engines' runs are not services. A map entry `<VMID>:@container` stops the whole container
with `pct stop` instead; an already-stopped container counts as stopped. While CT 125 holds
both cards the map is `0000:03:00.0=125:@container,0000:83:00.0=125:@container`, so either
card's trip stops CT 125; the same holds for CT 128 and CT 130 while they hold the cards.
During an A/B run the map is `0000:83:00.0=<ct>:@container`: GPU 1
is idle with no entry, and an over-temp GPU 1 stops the container holding GPU 2. As for any
trip, check cooling before starting the container again.
