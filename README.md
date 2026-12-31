# Proxmox LLM lab

Configuration and measurements for a Proxmox server that runs local LLMs on two AMD Radeon
Pro V620s. Each provisioner creates or configures one container, VM or host service; each
number below comes from a test record in this repo, labelled with its build, hardware and
settings.

## Hardware

| Part | Installed |
| --- | --- |
| Board | ASRock Rack ROMED8-2T: seven PCIe 4.0 x16 slots, all CPU-direct; AST2500 BMC |
| CPU | AMD EPYC 7532, 32 cores / 64 threads |
| Memory | 512 GB DDR4-3200 ECC, 8 × 64 GB 3DS RDIMMs, one per channel |
| GPUs | 2 × Radeon Pro V620 (Navi 21, gfx1030), 32 GB each, on CPU-direct Gen4 x16 slots |
| Cooling | A 9733 blower per V620, driven over IPMI ([gpu-blower-control](pro-v620/gpu-blower-control/README.md)) |
| Storage | Samsung 860 EVO 1 TB SATA (host and guest disks); BIWIN NV7400 2 TB NVMe (the model store) |

The server moved to this board on 2026-09-16, from a B550 desktop board that ran a Radeon RX
6700 XT and then the two V620s. [b550-platform.md](b550-platform.md) keeps what it measured.

## What each GPU serves

| Card | Container | Model | Engine |
| --- | --- | --- | --- |
| GPU 1 `0000:03:00.0`, GPU 2 `0000:83:00.0` | CT 125 `ds41-strata` | NemoChonk-Nano-95B-A7B-Preview since 2026-12-21, UD-Q4_K_XL with its MTP draft and the picture encoder | llama.cpp on ROCm 10.2 (HIP), split over the two cards with `-sm tensor`, 144K context in one slot, unloaded after 30 minutes without a request ([ds41/](pro-v620/ds41/README.md#serving-nemochonk-ct-125)) |

CT 126, CT 128 and CT 130 also run on both cards, for tests, and are stopped otherwise.
`ds41-host.sh take <ct>` gives one of them the cards and stops CT 125
([ds41/](pro-v620/ds41/README.md#the-cards-ds41-hostsh)).

### Served before

| Model | Where, until | Measured |
| --- | --- | --- |
| DeepSeek-V4.1-Flash on Strata's engine | CT 125: GPU 2 from 2026-10-31, both cards from 2026-12-07 to 2026-12-21. The service is disabled; its engine, config and model files are kept | In [marchah/strata-v620](https://github.com/marchah/strata-v620) (private); the two-card check is in [ds41/](pro-v620/ds41/README.md#serving-on-two-gpus) |
| Qwen3.6-35B-A3B UD-Q5_K_XL with its MTP head, on llama.cpp Vulkan | CT 120 on GPU 1, removed on 2026-12-07 | One stream: 117 t/s on code, 92 on prose; cold prefill at 16k: 1,346 t/s ([pro-v620/](pro-v620/README.md#benchmarks)) |
| Qwen3.8-Flash-Next UD-Q4_K_XL, with part of the experts in system RAM | CT 123 on GPU 2, 2026-09-18 to 2026-10-31, removed on 2026-12-03 | Strata v0.1.44.1 on one card: 49.2 t/s, and 1,008 t/s on a 23k-token prompt, against 18.2 and 340 for llama.cpp ([record](pro-v620/qwen38-flash-next/runs/2026-10-16-strata.md#stage-8-against-llamacpp)) |

## Findings

- **An undervolt can corrupt results silently.** At −100 mV, repeated perplexity runs on both
  V620s disagreed with each other under prefill load, with no sign from the kernel or the
  output; every run at 0 mV was bit-identical (2026-10-01, llama.cpp b11018 Vulkan,
  Qwen3.6-35B-A3B on wikitext-2). −100 mV had passed a full load batch without a GPU fault.
  Both cards run at stock voltage; qualify any offset with repeated perplexity runs
  ([undervolt/](pro-v620/undervolt/README.md)).
- **Vulkan or ROCm depends on the workload.** On llama.cpp b11018, in a passthrough VM with
  `amdgpu-dkms` 7.1.3, ROCm 10.0 decoded Qwen3.6-35B-A3B 12–17% slower than Vulkan but
  prefilled up to 23% faster at 32k (2026-10-01). A dense coder, Qwen3.8-27B UD-Q4_K_XL with
  its MTP head in one 128k slot, finished a 126k-token coding-agent session 24% sooner on
  ROCm, 12.8 against 16.9 min (2026-10-02): a coding agent prefills far more than it
  generates ([rocm-ab/](pro-v620/rocm-ab/README.md)).
- **Memory bandwidth depends on DIMM cooling.** STREAM Copy reaches 152.7 GB/s on all eight
  channels, 75% of the theoretical 204.8 GB/s, and drops to a third when a DIMM reaches 66 °C
  ([memory bandwidth](pro-v620/host-memory/README.md#bandwidth)).
- **The two cards are not interchangeable for measurements.** Under `llama-bench` (b11505,
  Mesa 26.2.4, 2026-10-08), GPU 2 ran Qwen3.6-35B-A3B 3.4–4.8% slower in prefill and 1.1–1.3%
  slower in decode, at about 115 MHz lower sclk with the same limits
  ([record](pro-v620/runs/2026-10-08-card-ab.md)).

## How it is measured

- **Endpoint benchmarks** run from a disposable container, CT 200
  ([bench-runner/](bench-runner/README.md)), against any OpenAI-compatible `/v1` endpoint:
  regression items, plus agent-session and document-ingestion workloads on real repository
  text. `make bench` drives them through [Ansible](ansible/README.md) and writes
  `REPORT.md` and `SLO.md`; [BENCHMARKS.md](bench-runner/BENCHMARKS.md) has the workloads and
  schemas.
- **Each test campaign gets a record**, committed as a plan before the run and completed
  after it ([TEST-RECORDS.md](pro-v620/TEST-RECORDS.md)). The code runs pinned to a commit, and
  the environment (build and checksum, backend, kernel, firmware, card identity, power,
  DIMMs, the server's command line) is captured, not typed.
- **Comparisons are interleaved**, with at least three repetitions, matched model hashes,
  binary, prompts, depth and power settings, and every guest the test does not use shut down.
  Output correctness is checked alongside speed, a speculative-decoding test includes a
  control without it, and each phase reports power, clocks and CPU use.

## Component guides

| Guide | Covers |
| --- | --- |
| [pro-v620/](pro-v620/README.md) | The V620s: passthrough, recovery after a DRM renumber, and CT 120, removed on 2026-12-07: its settings, provisioner and backup |
| [qwen38-flash-next/](pro-v620/qwen38-flash-next/README.md) | Qwen3.8-Flash-Next, retired with CT 123 on 2026-12-03: its CPU/GPU placement measurements, and the sweep tools and thermal guard |
| [host-memory/](pro-v620/host-memory/README.md) | The host's memory bandwidth, the BIOS settings that act on it, and the DIMM thermal throttle |
| [strata/](pro-v620/strata/README.md) | The Strata engine on HIP (ROCm 10.0) for Flash-Next in CT 123, retired on 2026-12-03, and its sweep tools |
| [ds41/](pro-v620/ds41/README.md) | CT 125-128: CT 125's NemoChonk server, DeepSeek-V4.1-Flash on Strata's engine, llama.cpp and Project Maya, and moving the cards between containers |
| [qwen4/](pro-v620/qwen4/README.md) | CT 130: Qwen4-35B-A3B on llama.cpp's Vulkan build for coding agents, its server layouts and test records |
| [glm53-flash/](pro-v620/glm53-flash/README.md), [maya/](pro-v620/maya/README.md), [mimo-v26-pro/](pro-v620/mimo-v26-pro/README.md) | GLM-5.3-Flash and MiMo-V2.6-Pro-RL: tested, not deployed |
| [spec-ab/](pro-v620/spec-ab/README.md) | Speculative decoding on CT 120, before its removal: MTP, draft length, DFlash |
| [rocm-ab/](pro-v620/rocm-ab/README.md) | Vulkan against ROCm in a passthrough VM |
| [undervolt/](pro-v620/undervolt/README.md), [gpu-blower-control/](pro-v620/gpu-blower-control/README.md), [gpu-thermal-watchdog/](pro-v620/gpu-thermal-watchdog/README.md) | Power, fans, and the watchdog that stops a service at 102 °C junction / 101 °C memory |
| [bench-runner/](bench-runner/README.md), [ansible/](ansible/README.md) | The benchmark suite and its orchestration |
| [docker-host/](docker-host/README.md) | A Debian VM with Docker, Compose and Portainer |
| [host-notifications/](host-notifications/README.md) | Proxmox notifications to Slack |
| [b550-platform.md](b550-platform.md) | The earlier B550 platform: RX 6700 XT results, fan control and the first tests of the two V620s |

## Guests

| ID | Name | Service | Guide |
| --- | --- | --- | --- |
| CT 125 | `ds41-strata` | NemoChonk-Nano-95B-A7B on llama.cpp (HIP) on both GPUs, API `:1234`; DeepSeek-V4.1-Flash on Strata's engine is installed, disabled | [ds41/](pro-v620/ds41/README.md) |
| CT 126 | `ds41-llama` | DeepSeek-V4.1-Flash on llama.cpp (HIP and Vulkan), the comparison engine; started only for a run, on both GPUs | [ds41/](pro-v620/ds41/README.md) |
| CT 128 | `ds41-maya2` | DeepSeek-V4.1-Flash on Project Maya's engine (`maya-ds4`, v1.2.5), the comparison engine; started only for a run, on both GPUs | [ds41/](pro-v620/ds41/README.md) |
| CT 130 | `qwen4` | Qwen4-35B-A3B on llama.cpp's Vulkan build, for coding agents on both GPUs, API `:1234`; stopped, test done 2026-12-11; `ds41-host.sh take 130` gives it the cards | [qwen4/](pro-v620/qwen4/README.md) |
| CT 200 | `bench-runner` | Disposable OpenAI-compatible endpoint benchmarks | [bench-runner/](bench-runner/README.md) |

| VMID range | Purpose |
| --- | --- |
| 100–119 | Infrastructure/services |
| 120–139 | AI/LLM containers |
| 140–159 | Databases |
| 200–299 | Test/temporary containers |
| 300+ | VMs |

## Host storage

| Proxmox storage | Device | Holds |
| --- | --- | --- |
| `local`, `local-lvm` (thin) | Samsung 860 EVO 1 TB, SATA | Host root, templates, guest root disks |
| `models` (thin) | BIWIN NV7400 2 TB, NVMe Gen4 x4 | The shared GGUF store |
| `Synology-Backup` (NFS) | A NAS share | Weekly vzdump archives |

The GGUF store is an LVM-thin pool on the whole NVMe holding one ext4 volume,
`models/shared`, sized to the whole pool and mounted at `/mnt/models`. The unprivileged CT
125-128 bind `/mnt/models/store` (owned by UID 1000) read-only at `/models`. Each GGUF is
stored once, and survives `pct destroy`. It is not ZFS: the ARC would cache the mmapped
GGUFs a second time next to the page cache. Its `/etc/fstab` entry:

```text
/dev/models/shared /mnt/models ext4 defaults,noatime,nofail,x-systemd.before=pve-guests.service 0 2
```

- A bind mount blocks `pct snapshot` for every container that has one. vzdump skips it.
- CT 125-128 write only its `dev/` folder, which they mount at `/models-dev`. CT 120's
  provisioner binds the store writable at `/models`: its `llamacpp` user is UID 1000.
- The fstab entry uses `nofail`, so a missing NVMe does not stop the host booting:
  `store/` is then absent and a container that binds it refuses to start instead of
  serving an empty `/models`. `nofail` also drops the mount's boot ordering, so the entry
  adds `x-systemd.before=pve-guests.service` to make guest autostart wait for it.
- Proxmox offers `models` as a target for guest disks. Keep them off it: the store
  volume takes the whole pool, so another volume would overcommit it.

`df -h /mnt/models` shows current use.

## Provisioning

Run provisioning scripts on the Proxmox host as root; each accepts environment overrides
and `--help`. From a checkout on the host:

```bash
./pro-v620/create-lxc-llamacpp-qwen3.6-35b-a3b.sh   # CT 120, removed 2026-12-07; rebuilds it
./bench-runner/create-lxc-bench-runner.sh
./docker-host/create-vm-docker-host.sh
```

The DeepSeek containers have their own provisioner
([ds41/](pro-v620/ds41/README.md#create)).
GPU folders own their model/runtime assumptions, including passthrough, memory
sizing and flags. Read the component guide before provisioning.

Provisioners also support running directly from GitHub, for example:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/marchah/Proxmox/main/bench-runner/create-lxc-bench-runner.sh)"
```

`make check`, `make bench` and `make context-sweep` run from the repo root
([Ansible](ansible/README.md)). Keep downloaded models and generated results out of git.
