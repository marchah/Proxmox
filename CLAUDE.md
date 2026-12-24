# Repository guidance

This repo provisions and operates a Proxmox AI homelab. macOS is the authoring
machine; provisioning and host-service scripts run on the Proxmox host as root.
Use component READMEs for deployment commands, defaults, and measurements.

## Where to look

- [README.md](README.md): the hardware, what each GPU serves with headline measurements,
  the component guides, guest inventory and VMID allocation.
- [pro-v620/](pro-v620/README.md): GPU passthrough, and CT 120's Qwen3.6 serving, removed on
  2026-12-07: its settings and measurements, the provisioner and the backup to rebuild it.
- [qwen38-flash-next/](pro-v620/qwen38-flash-next/README.md): Qwen3.8-Flash-Next, retired
  with CT 123 on 2026-12-03. Its placement measurements and test records, and the placement
  sweep, thermal guard and VRAM residency tools.
- [host-memory/](pro-v620/host-memory/README.md): the host's memory bandwidth (STREAM,
  read-only), the BIOS settings measured against it, and the DIMM thermal throttle.
- [strata/](pro-v620/strata/README.md): the Strata engine (HIP, ROCm 10.0) for Flash-Next in
  CT 123, retired on 2026-12-03; its test records and sweep tools.
- [glm53-flash/](pro-v620/glm53-flash/README.md): GLM-5.3-Flash model notes and test
  records; not deployed.
- [maya/](pro-v620/maya/README.md): Project Maya (HIP) for GLM-5.3-Flash, tested in CT 123
  before its removal; kept for its test records.
- [mimo-v26-pro/](pro-v620/mimo-v26-pro/README.md): MiMo-V2.6-Pro-RL model notes, RAM fit
  and test records; not deployed.
- [ds41/](pro-v620/ds41/README.md): CT 125-128. CT 125 serves NemoChonk-Nano-95B-A7B on
  llama.cpp (`nemochonk-llama.service`) on both GPUs since 2026-12-21 and frees them after 30
  minutes without a request (the next request loads the model). DeepSeek-V4.1-Flash on
  Strata's engine (`strata-deepseek.service`) is installed there but disabled; the other
  containers run it on llama.cpp and Project Maya. `ds41-host.sh take 125` gives CT 125
  both cards, `take 126` (llama.cpp) and `take 128` (Maya) give that container both cards for
  an A/B run, and `take 127` gives CT 127 GPU 2 alone. CT 126 and CT 127 were destroyed on
  2026-12-08; CT 126 was created again on 2026-12-14 for llama.cpp on both cards.
- [qwen4/](pro-v620/qwen4/README.md): CT 130, Qwen4-35B-A3B (Unsloth UD-Q4_K_XL, vision on)
  on llama.cpp's Vulkan build for coding agents. It held both cards for its test from
  2026-12-09 to 2026-12-12 and is stopped; `ds41-host.sh take 130` gives it both cards and
  stops CT 125. `qwen4-layout` picks one server across both cards or one per card.
- [bench-runner/](bench-runner/README.md) and [ansible/](ansible/README.md): endpoint
  benchmarks, telemetry and reports.
- [docker-host/](docker-host/README.md): provisioner for a Debian VM with Docker, Compose and Portainer.
- [host-notifications/](host-notifications/README.md): Proxmox notifications to Slack.

## Editing conventions

- Keep GPU/model/engine provisioning explicit in its own script. Follow the existing
  config block → helpers → ordered `main()` pipeline, with quoted heredocs for scripts
  sent through `pct exec ... bash -s`.
- Update release tags and checksums together. Change repository pins when updating
  a live installation so a rebuild reproduces it.
- Keep model weights, generated results, caches and secrets out of git. Push secrets
  as mode-600 files and remove temporary copies. Private channel IDs belong in env
  files, with examples committed separately.
- Keep docs about current behavior. Replace incorrect statements in place; delete
  superseded instructions and duplicate explanations. Git history holds the change
  narrative. Label measurements with the build, hardware and settings used.
- Host services use an idempotent `install.sh`, systemd unit and `.env` file.
- Put comments on their own lines in systemd `EnvironmentFile` files; inline
  comments become part of the value.

### Standalone installs

Provisioners support both a local checkout and individual downloads from GitHub raw.
When adding or renaming shipped files, update the matching download list:

- `bench-runner/create-lxc-bench-runner.sh`: `files=(...)` in `download_benchmark_suite`.

### Validation

Use `bash -n` and `shellcheck` for changed shell scripts, including extensionless
launchers. Parse/compile changed Python files. `make check` syntax-checks the Ansible
playbook; `make bench` and `make context-sweep` operate the remote lab and are not
local tests. There is no CI or general automated test suite.

## GPU operating constraints

The ROMED8-2T has two V620s on CPU-direct Gen4 x16 slots:

| PCI address | Workload | Blower |
| --- | --- | --- |
| `0000:03:00.0` | CT 125 `nemochonk-llama`, with GPU 2; CT 126 or CT 128 for A/B runs, after `ds41-host.sh take 126` or `take 128`; CT 130 `qwen4`, with GPU 2, after `take 130`; idle during an A/B run on CT 127 | FAN5 |
| `0000:83:00.0` | CT 125 `nemochonk-llama`, with GPU 1; CT 126, CT 127 or CT 128 for A/B runs, after `ds41-host.sh take 126`, `take 127` or `take 128`; CT 130 `qwen4`, with GPU 1, after `take 130` | FAN4 |

- The two cards are not interchangeable for measurements: compare a result only with
  others taken on the same card.
- Pin passthrough by `/dev/dri/by-path/pci-<address>-render`, resolving the real
  destination node name. `cardN` numbering can change after hardware/kernel changes;
  follow the recovery procedure in `pro-v620/README.md`.
- Verify the runtime sees the expected number of devices and the intended cards hold the
  model: ROCm lists two GPUs in CT 125, CT 126 or CT 128 and one in CT 127, and RADV two in
  CT 130, which `ds41-host.sh take` checks; RADV lists one in a one-card llama.cpp container such
  as a rebuilt CT 120. In CT 130 `Vulkan0` is GPU 1 (`0000:03:00.0`). CT 120's startup
  guard catches CPU fallback, but not GTT spill. Read free VRAM and GTT together after a
  real request.
- No two containers may own the same card. `ds41/ds41-host.sh` gives CT 125, CT 126, CT 128 or CT 130
  both cards, or CT 127 GPU 2 alone with GPU 1's DRM nodes denied, releases the others, and
  changes passthrough, `onboot` and the watchdog service map together. It refuses while a
  rebuilt CT 120 holds a card it would hand over. `ct120-cutover.sh`, `strata/use-engine.sh`
  and `glm53-flash/ct123-test-host.sh` moved cards to and from CT 123 and are retired with it.
- A rebuilt CT 120 (`pro-v620/README.md`) runs llama-server with `--reasoning off
  --reasoning-format auto`. The first disables thinking; the second removes empty think
  tags from response content. Revalidate response content and tool calls when changing
  these flags or the KV cache type.
- A rebuilt CT 120 runs its model's MTP head (`--spec-type draft-mtp --spec-draft-n-max 3`)
  with q8_0 KV. Keep q8_0: at 262k, f16 KV spills ~2 GiB to GTT and decodes slower than no
  speculation. Measure a spec change at two concurrent streams too, not just one; see
  `pro-v620/spec-ab/`.
- llama.cpp's `--load-mode dio` pins the CPU experts as GTT (about 57 GiB for Flash-Next
  at `-ncmoe 37`), so the GTT total is not spill there; read requested minus resident VRAM
  (`vram-residency-sampler.py`).
- [gpu-blower-control/](pro-v620/gpu-blower-control/README.md) drives FAN4/FAN5 via
  IPMI; [undervolt/](pro-v620/undervolt/README.md) keeps both cards at stock 0 mV.
  −100 mV silently corrupts compute under prefill load. Qualify any offset with
  `ppl-determinism.sh`: repeated perplexity runs must be bit-identical.
  Confirm physical fan pairing after rewiring. The BMC manages CPU/DIMM cooling; its
  curve reaches 100% at 58 °C because the DIMMs cap memory bandwidth to a third at
  66 °C. Even at full fan speed, sustained full-bandwidth load leaves about 1 °C. See the [memory bandwidth notes](pro-v620/host-memory/README.md#dimm-thermal-throttle).
- `pro-v620/amdgpu-lockup-timeout.sh` sets amdgpu's compute job timeout to 10 s (default
  2 s, after which the ring resets and Vulkan returns `ErrorDeviceLost`). GLM-5.3-Flash
  prompts past about 65k tokens need it; it applies after a host reboot.
- [gpu-thermal-watchdog/](pro-v620/gpu-thermal-watchdog/README.md) stops the mapped
  service at 102 °C junction / 101 °C memory and leaves it stopped. A trip warrants
  checking cooling before restarting. Keep its map aligned with the owning units: both
  cards to `<ct>:@container` for whichever of CT 125, CT 128 or CT 130 holds them
  (`125:@container` while CT 125 does). During
  a one-card A/B run GPU 1 is idle with no map entry, so an over-temp GPU 1 stops every mapped
  workload.
- The watchdog cannot stop a manually launched benchmark. Use an independent
  thermal guard. The B550 harness in `gpu-ab-bench/` and `fan-control/` target the
  retired board; use the ROMED8-2T guard in `qwen38-flash-next/` for current sweeps.

## Benchmark conventions

- Each test campaign gets a record in `<model dir>/runs/`: the plan is committed before
  the run and the results are appended after it; see
  [pro-v620/TEST-RECORDS.md](pro-v620/TEST-RECORDS.md). Run code staged by commit
  (`pro-v620/push-harness.sh`; `make bench` refuses uncommitted benchmark code) and
  paste the environment from `pro-v620/capture-env.sh` rather than typing it. Shut down
  every guest a test does not use before it runs, and ask the owner before starting them
  again afterwards.
- Interleave configurations with at least three repetitions. Match model hashes,
  binary, prompt set, context depth and power settings. Check output correctness as
  well as speed; include a non-speculative control when testing a drafter.
- Quote decode with prompt class and depth, and report prefill separately.
- CT 200 CPU/RAM/process telemetry describes the client. Use
  `bench-runner/host/run-with-target-telemetry.sh` for model-server metrics and the
  BMC's DIMM temperatures; after merging telemetry, regenerate reports with
  `finalize-run.py`.
- The in-container suite layers local model config, profile defaults and process
  env overrides, checks `/v1/models`, runs enabled targets, then writes JSON/JSONL
  results and `REPORT.md`/`SLO.md`. See `bench-runner/BENCHMARKS.md` for schemas.
- `make bench` has no target: `GPU=1` stops with an error since CT 120's removal on
  2026-12-07, and `GPU=2` (and `MODEL=glm53f`) since CT 123's. A rebuilt CT 120 is
  benchmarked again once GPU 1 leaves `retired_gpus` in `ansible/benchmark.yml`. The batch
  ends with the agent-session and document-ingestion workloads, run at the server's
  operational slots on real repository text; `SUITE=short` runs only the regression items,
  `SUITE=workloads` only the workloads. See `bench-runner/BENCHMARKS.md`.
- Wrappers in `/usr/local/bin` need a login shell through `pct exec`:
  `pct exec 200 -- bash -lc 'llm-bench-baseline'`.
