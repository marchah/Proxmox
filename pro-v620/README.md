# Radeon Pro V620

The ROMED8-2T host has two Radeon Pro V620s (Navi 21 / gfx1030, 32 GB each),
both on CPU-direct Gen4 x16 slots. Deployment since 2026-12-21:

| PCI address | Container | Runtime |
| --- | --- | --- |
| `0000:03:00.0` | CT 125 `ds41-strata` | [NemoChonk-Nano-95B-A7B](ds41/README.md#serving-nemochonk-ct-125) on llama.cpp on both cards, `nemochonk-llama.service`, API `:1234` |
| `0000:83:00.0` | CT 125 `ds41-strata` | the same |

CT 126 `ds41-llama` (llama.cpp), CT 128 `ds41-maya2` (Project Maya) and CT 130 `qwen4`
([Qwen4-35B-A3B](qwen4/README.md)) take both cards for their tests and are stopped otherwise.
[`ds41/ds41-host.sh take <ct>`](ds41/README.md#the-cards-ds41-hostsh) moves the cards, and
`take 125` gives them back to CT 125.

CT 120 `llamacpp`, removed on 2026-12-07, served Qwen3.6-35B-A3B on `0000:03:00.0`.
[CT 120](#ct-120-provisioning) below records its settings and measurements, and how to
rebuild or restore it. CT 123 `gpu2`, removed on 2026-12-03, served
[Qwen3.8-Flash-Next](qwen38-flash-next/README.md) on `0000:83:00.0`.

Each card has a 9733 blower controlled by [gpu-blower-control](gpu-blower-control/README.md)
over IPMI: FAN5 cools `03:00.0`, FAN4 cools `83:00.0`. Both run at stock voltage: the
[−100 mV undervolt](undervolt/README.md) silently corrupted compute under prefill load. The
[thermal watchdog](gpu-thermal-watchdog/README.md) stops the owning service at
102 °C junction / 101 °C memory and leaves it stopped until the cooling fault is resolved.

## CT 120 provisioning

> **Removed 2026-12-07.** CT 120 was destroyed with its root disk, and its Qwen3.6 GGUF is no
> longer in the [model store](../README.md#host-storage). This section and the CT 120 sections
> after it record its settings, measurements and procedures, which apply to a rebuilt CT 120.
> The provisioner below rebuilds it and downloads the model. The vzdump backup of 2026-12-06
> restores the container without its model, because vzdump skips the store's bind mount: put
> the GGUF back at the env file's `MODEL_PATH` before starting `llamacpp.service`.
>
> ```bash
> pct restore 120 Synology-Backup:backup/vzdump-lxc-120-2026_12_06-01_00_18.tar.zst
> ```
>
> CT 125 holds `0000:03:00.0` since 2026-12-07: first put it on GPU 2 alone
> ([ds41](ds41/README.md#the-cards-ds41-hostsh)). A restored container keeps the DRM node
> names it was provisioned with: check them first
> ([Recovering after a DRM renumber](#recovering-after-a-drm-renumber)). After either, add
> `0000:03:00.0=120:llamacpp` to the [thermal watchdog](gpu-thermal-watchdog/README.md)'s
> `GPU_SERVICE_MAP`, and remove GPU 1 from `retired_gpus` in `ansible/benchmark.yml` so
> `make bench` runs on it again.

`create-lxc-llamacpp-qwen3.6-35b-a3b.sh` creates a privileged Ubuntu 24.04 LXC
with a pinned llama.cpp Vulkan release and a checksum-verified model.

| Setting | Shipped value |
| --- | --- |
| Engine | llama.cpp `b12774` (v1.1.0), prebuilt Vulkan x64 |
| Model | `unsloth/Qwen3.6-35B-A3B-MTP-GGUF`, `Qwen3.6-35B-A3B-UD-Q5_K_XL.gguf` (MTP head kept) |
| Alias | `qwen3.6-35b-a3b` |
| GPU | `0000:03:00.0`, all layers offloaded |
| Context / parallel slots | `262144` / `2` (131072 tokens per slot) |
| Attention / batch / ubatch | `on` / `4096` / `1024` |
| KV cache | `q8_0` K and V |
| Speculative decoding | `--spec-type draft-mtp --spec-draft-n-max 3` (the model's own MTP head) |
| Reasoning / format | `off` / `auto` |
| API | `0.0.0.0:1234` |
| Container RAM / model storage | 16384 MB / `/models` bound from the shared store `/mnt/models/store` |

This MoE has 35B total parameters and about 3B active per token. Its ~27.2 GB
weights, including the MTP head, fit one card. At the 256k context ceiling, a
recorded load used about 30.0 GiB of 30704 MiB exposed VRAM after a request, leaving
little transient headroom. Its ~610 MiB of GTT is not spill: llama.cpp keeps each
context's graph inputs in pinned host memory, mostly an F16 attention mask of
`n_ctx_slot × n_ubatch` (256 MiB here), once for the model and once for the MTP head.
That baseline held while free VRAM varied by 2.3 GiB; spill is GTT above it. With f16
KV the same load spills ~2 GiB to GTT and decodes slower than without speculation.
Check free VRAM and GTT after changing context, KV type, batches or the binary.

The MTP head and q8_0 KV measured +49–77% single-stream decode on code, JSON and
tool calls, +17% on prose, +35–39% at 16k–48k depth, and +2–38% combined across
two concurrent streams. The A/B, its controls and the rejected arms (draft length 4,
DFlash) are in [spec-ab/](spec-ab/README.md).

Run from this directory on the Proxmox host as root, using an unused VMID, once the
[model store](../README.md#host-storage) is mounted:

```bash
./create-lxc-llamacpp-qwen3.6-35b-a3b.sh
# Example resource overrides:
VMID=124 MEMORY_MB=24576 CORES=8 ./create-lxc-llamacpp-qwen3.6-35b-a3b.sh
```

A VMID override does not allocate a free GPU; set `GPU_PCI_ADDRESS` to a card
with no competing workload. The script installs `/etc/llamacpp.env`,
`llamacpp.service`, and `/usr/local/bin/llamacpp-{serve,wait-health,reload}`.
Release tags and checksums are pinned in the script and must be updated together.

## Context and concurrency

Per-slot context is total context divided by parallel slots. `llamacpp-reload`
rewrites context/parallel settings, restarts the service and waits for `/health`:

```bash
pct exec 120 -- bash -lc 'llamacpp-reload 262144 2'   # shipped: 128k per slot
pct exec 120 -- bash -lc 'llamacpp-reload 262144 4'   # 64k per slot; benchmark for the workload
pct exec 120 -- bash -lc 'llamacpp-reload 262144 1'   # one 256k slot
```

The two-slot setting remains the verified production default. Four slots need
fresh validation with the current build and reasoning disabled. Longer *used*
contexts slow decode and cold prefill; increasing the ceiling alone does not
represent a throughput improvement.

## Response content

The generated serve script uses `--jinja` for tool calling and
`--reasoning off --reasoning-format auto` for clean answer content. Both reasoning
flags are required: `off` disables thinking, while `auto` removes the template's
empty `<think>` block from `content`. Using `--reasoning-format none` leaves those
tags in generated files. These flags survive `llamacpp-reload`, which changes only
context and parallelism.

`--cache-ram 0` disables the prompt cache after corrupted cached state caused
repeated garbage output on b10152. Revalidate cached follow-up requests before
re-enabling it.

## Operate and verify

```bash
pct exec 120 -- systemctl status llamacpp.service
pct exec 120 -- journalctl -u llamacpp.service -n 100 --no-pager
pct exec 120 -- vulkaninfo --summary   # exactly one V620 using RADV
curl http://llamacpp:1234/v1/models
cat /sys/bus/pci/devices/0000:03:00.0/mem_info_vram_used
cat /sys/bus/pci/devices/0000:03:00.0/mem_info_gtt_used
```

The container includes Mesa Vulkan and libglvnd/EGL libraries. Passthrough binds
only the selected GPU's DRM nodes, and the serve guard rejects missing RADV devices.

`--metrics` exposes prompt/completion token counters at `/metrics`. They reset
on restart, so a collector that reports monthly totals has to accumulate the deltas.

### Recovering after a DRM renumber

A hardware or kernel change can renumber DRM nodes. The source bind uses a
PCI-stable path, but the destination name was resolved at provisioning. Repair
CT 120's entries on the host, then restart:

```bash
conf=/etc/pve/lxc/120.conf
rn=$(basename "$(readlink -f /dev/dri/by-path/pci-0000:03:00.0-render)")   # current renderD*
cn=$(basename "$(readlink -f /dev/dri/by-path/pci-0000:03:00.0-card)")     # current card*
sed -i -E "s#(-render dev/dri/)renderD[0-9]+#\1${rn}#; s#(-card dev/dri/)card[0-9]+#\1${cn}#" "$conf"
pct stop 120 && pct start 120
pct exec 120 -- /usr/local/bin/llamacpp-wait-health   # blocks until serving (guard passes)
```

The DeepSeek containers take their cards through device entries that
`ds41/ds41-host.sh take <ct>` writes from the by-path links each time it runs, restarting
the container if they changed ([ds41](ds41/README.md#the-cards-ds41-hostsh)).

## Benchmarks

`make bench` benchmarked CT 120 from the repo root and stops with an error until CT 120 is
rebuilt; see [Ansible](../ansible/README.md) for runtime/context defaults. Its results are
in the gitignored `pro-v620/results/llamacpp/parallel-<n>/`.

CT 120's serving numbers are from the 2026-09-22 A/B in [spec-ab/](spec-ab/README.md):
b11018, the shipped flags (MTP head, q8_0 KV, 262k context, two slots), −100 mV,
`schedutil`, 512 output tokens, medians of 3 interleaved repetitions.

| Workload | Without MTP (f16 KV) | Shipped |
| --- | ---: | ---: |
| One stream: code / JSON / tool call, t/s | 78 / 79 / 77 | 117 / 136 / 137 |
| One stream: prose, t/s | 78 | 92 |
| One stream at 16k / 48k depth, t/s | 71 / 64 | 99 / 87 |
| Two streams, total t/s: code / JSON / prose | 115 / 115 / 115 | 140 / 159 / 117 |
| Cold prefill at 16k / 48k, t/s | 1,020 / 527 | 1,346 / 917 |

Gains are largest on predictable output (code, JSON, tool calls) and smallest on
free prose. Four slots and concurrency above two have not been measured on this
configuration ([an earlier one](#four-slots) has been).

### Flash attention and batch size

The `-fa on -b 4096 -ub 1024` defaults were chosen on the prior B550 platform
(b9835, 64k context, four slots). Flash attention added 26% aggregate throughput at
concurrency 4, 4.5% single-stream, cut TTFT by about 40% and saved 0.5 GiB of VRAM.
`-ub 1024 -b 4096` added about 3% at the saturation knee and 2–7% on 512–2,048-token
prefills. `llama-bench` cannot use `-b 4096` on this card (RADV out of memory); the
server can.

### Four slots

Three batches of 2026-06-29 and 2026-07-02 on the B550 platform measured four slots of 64k, on
b9835 with Qwen3.6-35B-A3B, flash attention, f16 KV and no MTP head, one at 0 mV and two at
−100 mV. Prompts were distinct, about 512 tokens in and 128 out, 32 requests per point:

| Concurrent streams | 1 | 2 | 4 | 8 | 16 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Total t/s | 63 | 91–92 | 123–124 | 123–124 | 121–123 |
| p95 latency, s | 2.0–2.1 | 2.8–2.9 | 4.2–4.3 | 8.4–8.5 | 16.8–17.1 |

Throughput stops growing once every slot is busy, and each doubling of the streams after that
doubles the latency.

### Test records

Records about the cards themselves, per [TEST-RECORDS.md](TEST-RECORDS.md).
[`card-ab.sh`](card-ab.sh) runs `llama-bench` on each card from one container that holds
both, in alternating order, and samples each card's clocks, power and temperature.

| Date | Build | Backend | Record | Status |
| --- | --- | --- | --- | --- |
| 2026-10-08 | b11505 | Vulkan, Mesa 26.2.4 | [The two cards compared on the ROMED8-2T](runs/2026-10-08-card-ab.md) | done |

- On the ROMED8-2T, `0000:83:00.0` ran Qwen3.6-35B-A3B under `llama-bench` 3.4–4.8% slower
  in prefill and 1.1–1.3% slower in decode than `0000:03:00.0`, at about 115 MHz lower
  sclk with the same clock ceiling, power cap and voltage offset. Qwen3.8-Flash-Next at
  `-ncmoe 34` showed no difference beyond the pass-to-pass spread.

## Backend and power

Vulkan/RADV is the backend of CT 120's and CT 130's llama.cpp. ROCm 10 also runs in an LXC, on
the host's in-tree `amdgpu`: CT 125's llama.cpp (HIP) and Strata engine use ROCm 10.2, and CT 126 and CT 128 the
newest series when they were created ([ds41](ds41/README.md)); CT 126 builds llama.cpp for
both Vulkan and HIP. Flash-Next's Strata engine ran ROCm 10.0 in CT 123
([strata](strata/README.md)).
The llama.cpp comparison below ran ROCm 10.0 in a passthrough VM with AMD's
`amdgpu-dkms`, measured 2026-10-01 on `b11018` ([rocm-ab](rocm-ab/README.md)):

- **The VM costs nothing measurable:** within ±1.8% of the LXC, with bit-identical
  perplexity.
- **ROCm decodes slower:** 12–17% slower on Qwen3.6-35B-A3B and 7–8% slower on
  Qwen3.8-27B.
- **ROCm prefills faster at depth:** the advantage grows with depth, reaching +23% and +18%
  at 32k.

With CT 120's MTP speculative decoding, ROCm tied on its real traffic: deep-context
prefill offset slower decode. CT 120 stayed on Vulkan because ROCm could not fit its
production ubatch in VRAM (no GTT overflow) and decoded 7–16% slower in chat and tool calls.

A dense coder is the opposite case. Qwen3.8-27B Q4 with its MTP head, in one 128k slot,
finishes a 126k-token coding-agent session 24% sooner on ROCm (12.8 vs 16.9 min).
Vulkan decodes 10–19% faster, but ROCm prefills 33–59% faster, and a coding agent
prefills far more than it generates. DFlash2 loses to MTP on both backends. Two
concurrent agents keep the gap (16.3 vs 21.2 min), but ROCm fits two slots only at ~96k
context each, where Vulkan fits 2×128k.

The V620 power cap is firmware-locked at 250 W and its OverDrive interface has
no clock-ceiling control. The supported power adjustment is a GFX voltage offset;
see [undervolt/README.md](undervolt/README.md) for installation and measured power
savings. After a driver rebind or reset, reapply the offset with
`systemctl restart gpu-undervolt` and verify `pp_od_clk_voltage`.

amdgpu treats any GPU job longer than `lockup_timeout` as a hang. It resets the ring, and
llama-server fails the request with `ErrorDeviceLost`. The default is 2,000 ms, and
GLM-5.3-Flash ran past it on prompts longer than about 65k tokens at micro-batch 4096
([stage 5a](glm53-flash/runs/2026-10-10-configurations.md)). `amdgpu-lockup-timeout.sh`
raises the compute timeout to 10 s (`2000,10000,2000,2000`, GFX, compute, SDMA, video)
through `/etc/modprobe.d/amdgpu-lockup-timeout.conf`. It applies after a reboot; check
`/sys/module/amdgpu/parameters/lockup_timeout`. The host log reports a timeout as `ring
comp_<n> timeout`.

## Requirements

- Proxmox host with `pct`, `pveam`, and an available Ubuntu 24.04 template.
- An amdgpu-bound V620 with `/dev/dri/by-path` entries.
- Network access for the pinned llama.cpp release and ~27 GB model download.
