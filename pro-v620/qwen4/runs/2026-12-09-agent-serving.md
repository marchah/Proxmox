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

- **Parts.** The run goes in five parts, and each starts only on the owner's command:
  `pro-v620/qwen4/agent-serving-test.sh <part>` from the staged harness, under `systemd-run`.
  1. `outputs`: the probes on `ref-gpu1`, `ref-gpu2`, `pair`, `split` and `tensor`, f16.
  2. `fit`: fit and heat, f16: `pair`, `split` and `tensor` at 4 and 8 slots.
  3. `speed`: the f16 speed stages from CT 200.
  4. `q8`: q8_0 on the best of pair, split and tensor: probes, fit at twice the slots, speed.
  5. `spec`: MTP, then DFlash 2, on the settled configuration.

  A part is added to the runner, committed and staged before it starts. Each part refuses to
  start unless CT 130 holds both cards and no other guest runs. It sets each configuration in
  `/etc/qwen4/<server>.env`, starts the servers with `systemctl start`, saves
  `../capture-env.sh 130 qwen4@<server>` once per configuration, and when it ends restores
  `/etc/qwen4` and starts the servers that were enabled before. Interleave configurations, at
  least three reps.
- **Probes:** `pro-v620/qwen4/probe.py`, greedy (temperature 0, top_k 1), no prompt cache, thinking at
  the model's default: code, prose, a coding-agent turn with `read_file` and `run_command` that
  must return a parseable call, and the screenshot `pro-v620/qwen4/fixtures/terminal-failure.png`, whose answer
  must name `test_expiry`, `test_ttl_cache.py` and line 42. A fifth probe, `nothink`, sends the
  code prompt with `reasoning_effort: "off"` and must answer without thinking (llama.cpp #33743
  and #33760 report errors with thinking off). Content, thinking and tool-call hashes are
  compared with `ref-gpu1`'s first rep.
- **Fit and heat:** `pro-v620/qwen4/fit.py`. Once both junctions are at or under 45 °C (or after
  300 s), every slot gets a cold 130,000-token request of repository text (the staged
  harness's scripts and docs, rotated so no two share a prefix) at once, then the image
  probe. `../qwen38-flash-next/vram-residency-sampler.py` samples each card's requested and
  resident VRAM, GTT, junction, memory temperature and power every second, and `fit.py bmc` the
  BMC's DIMM temperatures every 10 s. The aggregate cold prefill is recorded too; it is not the
  speed result.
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
- The watchdog maps both cards to `130:@container` and stops CT 130 at 102 °C. Each part also
  runs `../qwen38-flash-next/thermal-guard.sh` at 100 °C on both cards by address (CT 130's
  passthrough names render nodes, which the guard's `VMID` mode cannot match): a trip kills
  `llama-server`, the part stops, and the servers stay stopped until cooling is checked.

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
