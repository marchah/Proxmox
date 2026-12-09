# Qwen4-35B-A3B: serving coding agents on two cards

Plan committed 2026-12-09 · Run — · Status: planned

## Question

On CT 130, with Unsloth's UD-Q4_K_XL, vision on and thinking on, how should both V620s serve
several coding agents that each get a 128K context? One server across both cards (layer or
tensor split) or one server per card; f16 or q8_0 KV; and how many 128K slots fit?

## What answers it

For each configuration:

1. **Output.** Greedy probes with thinking on (code, prose, a tool call, an image) end their
   thinking and give a complete answer: no empty content, no `////`, the tool call parses.
   The `split` and `pair` servers give the same text as the one-card f16 reference; a
   `tensor` or q8_0 answer that differs is read and judged.
2. **Fit.** With every slot holding a 128K-deep request and one image request served, each
   card's requested VRAM is resident (`vram-residency-sampler.py`). llama.cpp's pinned
   `Vulkan_Host` compute buffer is in GTT by request (2,197 MiB for `split` at 8 slots, see
   ../README.md#memory) and does not count. The largest slot count that passes is the configuration's
   capacity.
3. **Speed.** The agent-session `coding` preset with as many concurrent sessions as the
   configuration has slots: aggregate and per-session decode, prefill per depth band, session
   wall time, and no cache misses.
4. **Heat.** No watchdog trip, junction under 95 °C on both cards during cold 128K first
   turns, hottest DIMM under 66 °C.

The result is the configuration with the highest aggregate decode at 4 and at 8 agents among
those that pass 1, 2 and 4. Whether to deploy it is decided separately.

## Configurations

| Name | Layout | KV | Slots × tokens | Why |
| --- | --- | --- | --- | --- |
| reference | `gpu1` alone, and `gpu2` alone once | f16 | 1 × 128K | one GPU; the output reference |
| pair | `gpu1` + `gpu2` | f16 | 1 × 128K per card | one server per card, about twice one card's throughput |
| split | `split` (layer) | f16 | 4 and 8 × 128K | one URL; the cards work one after the other |
| tensor | `tensor` | f16 | 4 and 8 × 128K | one URL with both cards working at once; experimental on Vulkan (#22648, #33341) |
| q8_0 | the best of pair, split and tensor | q8_0 | twice the f16 slots | q8_0 stopped Qwen3.8-27B's thinking (2026-08-22) and doubled 48K-deep prefill on CT 120 |
| MTP | the settled configuration | as settled | as settled | the model's own head, built into the shard |
| DFlash 2 | the settled configuration | as settled | as settled | Unsloth's `MTP/dflash-Qwen4-35B-A3B-Q8_0.gguf` (added 2026-12-09), if b13101 loads it (`draft-dflash2`) |

- Two GPUs: `split` and `tensor`. One GPU: `reference` and `pair`.
- **Left out: CPU only.** The question is how to serve several agents on the cards. **Left out:
  an optimized configuration that leaves resources free.** The owner gave both cards to this
  model.
- **Speculative decoding comes last**, on the settled configuration: each drafter against a
  no-speculation control with the same KV type, at one and two concurrent streams and at the
  slot count, quoting acceptance. Scan `--spec-draft-n-max` up from 1 until decode has clearly
  fallen past its peak, then time the best length and its neighbours.
- The vision encoder stays on the server's first device (`MMPROJ_OFFLOAD=on`), GPU 1 for `split` and `tensor`. If a configuration fits
  only with it on the CPU (`off`), that is reported, with the image encode time.

## Controls

- The one-card f16 reference gives the probe outputs every other configuration is compared to.
- The cards differ (GPU 2 is the slower one, ../../README.md): `pair` results are quoted per
  card, and `reference` runs once on each card.
- A no-speculation control for each drafter, as above.

## Method

- Stage the harness with `../push-harness.sh` and run `../capture-env.sh 130` before each
  stage. Each configuration is set in `/etc/qwen4/<server>.env` and started with
  `qwen4-layout`. Interleave configurations, at least three reps.
- **Probes:** greedy requests with thinking on, adapted from `../spec-ab/spec-probe.py`:
  code, prose, a tool call and one screenshot, hashed per configuration.
- **Fit:** fill every slot to 128K with the `coding` preset, send the image probe, and sample
  requested and resident VRAM per card with `../qwen38-flash-next/vram-residency-sampler.py`.
- **Speed:** `benchmark-agent-session.py` `coding:N` from CT 200 (../../bench-runner/BENCHMARKS.md),
  N = slots, plus `llm-bench-sweep concurrency --points 1 2 4 8`. The preset caps replies at
  160 and 512 tokens, which thinking would fill, so the speed stages run the servers with
  `EXTRA_ARGS="--reasoning off"`. Speed does not depend on what the tokens say; the probes
  cover thinking.
- **Telemetry:** `GPU_VMID=130 ../../bench-runner/host/run-with-target-telemetry.sh` for each
  card's power against 250 W, clocks, busy %, junction and memory temperatures, CPU cores in
  use, and the BMC's DIMM temperatures, per phase.
- Raw data on the host in `/root/qwen4-runs/<run-id>/`; summaries here.
- Expected duration: about a day.

**Open before the run**

- CT 200 does not exist on the host (`pct list`, 2026-12-09). Rebuild it with
  `../../bench-runner/create-lxc-bench-runner.sh`, or drive the sessions from another machine.

## Safety

- `ds41-host.sh take 130` stops CT 125 and turns its autostart off; CT 128 is already
  stopped. No other guest runs on the host. CT 200 runs only as the client.
- CT 125 stays stopped after the run until the owner decides (`ds41-host.sh take 125`).
- The watchdog maps both cards to `130:@container`. Run
  `VMID=130 UNIT=qwen4@<server> ../qwen38-flash-next/thermal-guard.sh` in a separate shell for
  every stage, since a hand-run benchmark is not a watchdog-mapped unit.

## Environment

Intended at plan time; replaced by `capture-env.sh` output when the run starts.

- llama.cpp `b13101`, `llama-b13101-bin-ubuntu-vulkan-x64.tar.gz` (sha256 `23e72df0…`).
- Mesa: the kisak PPA's build at install time.
- Model: `unsloth/Qwen4-35B-A3B-GGUF` at `3260a77d`, UD-Q4_K_XL (two shards) and `mmproj-F16.gguf`.
- Server flags: `/usr/local/bin/qwen4-serve` from `create-lxc-qwen4.sh`.
- Both cards at stock 0 mV and a 250 W cap.

---

## Results

## Deviations

## Conclusion
