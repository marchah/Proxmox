# Qwen4-35B-A3B: serving coding agents on two cards

Plan committed 2026-12-09 · Run from 2026-12-09 · Status: done 2026-12-11; part 5 ended early (Deviations)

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
  3. `speed`: the f16 speed stages from CT 200, on the configurations that fit in part 2:
     `pair`, `split` at 4 and 8 slots, and `tensor` at 4.
  4. `q8`: q8_0 on the best of pair, split and tensor: probes, fit at twice the slots, speed.
  5. `spec`: MTP, then DFlash 2, on the settled configuration.

  A part is added to the runner, committed and staged before it starts. Each part refuses to
  start unless CT 130 holds both cards and no other guest runs (`speed` allows CT 200, its
  client). It sets each configuration in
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
- **Speed:** from CT 200, which `pct list` did not show on 2026-12-09; part 3 rebuilds it with
  `bench-runner/create-lxc-bench-runner.sh` from the staged harness (`INSTALL_LM_EVAL=0`). In
  each cell `pro-v620/qwen4/speed-cell.sh` runs the workloads suite with only the agent sessions
  (../../bench-runner/BENCHMARKS.md), `coding:N` with N = slots and one rep each
  (`BENCHMARK_RUNS=1`; the interleaved cells give the three reps), then
  `run-sweep.py --mode concurrency --points 1 2 4 8 --requests 16` (512-token prompts,
  128-token replies). `pair` runs `coding:1` on both servers at once, then the sweep on both
  at once at points 1, 2 and 4, so 2, 4 and 8 requests in all. The preset caps replies at 160
  and 512 tokens, which thinking would fill, so the speed part runs the servers with
  `EXTRA_ARGS="--reasoning off"` and first checks that a reply carries no reasoning. Speed
  does not depend on what the tokens say; the probes cover thinking. Each cell starts once
  both junctions are at or under 45 °C (or after 300 s), as in part 2. `pro-v620/qwen4/speed.py`
  tabulates each cell: output tokens over wall time for all sessions, per-turn decode by
  depth band, warm-turn prefill, cache misses and errors, and the sweep.
- **Telemetry:** `GPU_VMID=130 ../../bench-runner/host/run-with-target-telemetry.sh` for each
  card's power against 250 W, clocks, busy %, junction and memory temperatures, CPU cores in
  use, and the BMC's DIMM temperatures, per phase.
- Raw data on the host in `/root/qwen4-runs/<run-id>/`; summaries here.
- Expected duration: about a day.

## Safety

- `ds41-host.sh take 130` stops CT 125 and turns its autostart off; CT 128 is already
  stopped. No other guest runs on the host. CT 200 runs only as the client.
- CT 125 stays stopped after the run until the owner decides (`ds41-host.sh take 125`).
- The watchdog maps both cards to `130:@container` and stops CT 130 at 102 °C. Each part also
  runs `../qwen38-flash-next/thermal-guard.sh` at 100 °C on both cards by address (CT 130's
  passthrough names render nodes, which the guard's `VMID` mode cannot match): a trip kills
  `llama-server`, the part stops, and the servers stay stopped until cooling is checked.

## Environment

Pasted from `capture-env.sh 130 qwen4@<server>` (part 1, 2026-12-09T18:37Z, harness `1387bd40d37b`); the cards from the same script at `2ae2512ad5cc` after part 1, since the first version listed no cards for render-node passthrough.

```json
{
 "host": {
  "kernel": "7.0.14-31-pve",
  "pve_manager": "9.3.1",
  "pve_firmware": "3.18-9",
  "cpu": "AMD EPYC 7532 32-Core Processor",
  "governor": "schedutil",
  "mem_gib": 504,
  "dimms": "8 x 64 GB M393A8K40B22-CAE at 3200 MT/s"
 },
 "guest": {
  "vmid": 130,
  "os": "Ubuntu 24.04 LTS",
  "kernel": "7.0.14-31-pve",
  "config": {
   "cores": "16",
   "hostname": "qwen4",
   "memory": "499255",
   "ostype": "ubuntu",
   "swap": "0"
  },
  "mesa": "26.3.1~kisak3~n",
  "vulkan_driver": "Mesa 26.3.1 - kisak-mesa PPA",
  "llamacpp": {
   "dir": "/opt/llamacpp/llama-b13101",
   "version": "version: 1.1.1-dev (build 13101, commit 882eca0e0)",
   "llama_server_sha256": "7f36170c5d7d7bd6ef406be35971bcd38ef9637f3e8283aa2014693ef4d83f20"
  },
  "model_files": [
   {
    "path": "/models/hf/Qwen4-35B-A3B-GGUF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf",
    "bytes": 24719106144
   },
   {
    "path": "/models/hf/Qwen4-35B-A3B-GGUF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf",
    "bytes": 11520258240
   },
   {
    "path": "/models/hf/Qwen4-35B-A3B-GGUF/mmproj-F16.gguf",
    "bytes": 899283200
   }
  ]
 },
 "cards": [
  {
   "pci": "0000:03:00.0",
   "unique_id": "150e6a6800f84ebe",
   "vbios": "113-D6030500-100",
   "vram_total_mib": 30704,
   "od_vddgfx_offset": "0mV",
   "power_cap_w": 250,
   "pcie_link": "16.0GT/s, x16 619Mhz"
  },
  {
   "pci": "0000:83:00.0",
   "unique_id": "99b104541144b36c",
   "vbios": "113-D6030500-100",
   "vram_total_mib": 30704,
   "od_vddgfx_offset": "0mV",
   "power_cap_w": 250,
   "pcie_link": "16.0GT/s, x16 619Mhz"
  }
 ]
}
```

Server command lines (`server_cmdline`):

- split: `/opt/llamacpp/current/llama-server --model /models/hf/Qwen4-35B-A3B-GGUF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf --mmproj /models/hf/Qwen4-35B-A3B-GGUF/mmproj-F16.gguf --mmproj-offload --image-max-tokens 8192 --device Vulkan0,Vulkan1 --split-mode layer --n-gpu-layers 99 --fit off --ctx-size 1048576 --parallel 8 --no-kv-unified --cache-type-k f16 --cache-type-v f16 --flash-attn on --batch-size 4096 --ubatch-size 1024 --jinja --reasoning-format deepseek --metrics --alias qwen4-35b-a3b --host 0.0.0.0 --port 1234`
- tensor: `/opt/llamacpp/current/llama-server --model /models/hf/Qwen4-35B-A3B-GGUF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf --mmproj /models/hf/Qwen4-35B-A3B-GGUF/mmproj-F16.gguf --mmproj-offload --image-max-tokens 8192 --device Vulkan0,Vulkan1 --split-mode tensor --n-gpu-layers 99 --fit off --ctx-size 1048576 --parallel 8 --no-kv-unified --cache-type-k f16 --cache-type-v f16 --flash-attn on --batch-size 4096 --ubatch-size 1024 --jinja --reasoning-format deepseek --metrics --alias qwen4-35b-a3b --host 0.0.0.0 --port 1234`
- ref-gpu1, and pair's first server: `/opt/llamacpp/current/llama-server --model /models/hf/Qwen4-35B-A3B-GGUF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf --mmproj /models/hf/Qwen4-35B-A3B-GGUF/mmproj-F16.gguf --mmproj-offload --image-max-tokens 8192 --device Vulkan0 --split-mode none --n-gpu-layers 99 --fit off --ctx-size 131072 --parallel 1 --no-kv-unified --cache-type-k f16 --cache-type-v f16 --flash-attn on --batch-size 4096 --ubatch-size 1024 --jinja --reasoning-format deepseek --metrics --alias qwen4-35b-a3b --host 0.0.0.0 --port 1235`

The model files' checksums are pinned in `create-lxc-qwen4.sh`, which checked them at download.

---

## Results

### Part 1: outputs

Run `20261209-p1-outputs`, harness `1387bd40d37b`, 2026-12-09 18:32 to 19:04 UTC: five probes on
six servers (`ref-gpu1`, `ref-gpu2`, `pair`'s two, `split` and `tensor`, f16 KV, `split` and
`tensor` at 8 slots) in three interleaved reps, 90 requests. No thermal-guard trip.

All 90 passed. Every thinking ended, no answer was empty, no text held `////`, every tool call
parsed, every screenshot answer named `test_expiry`, `tests/test_ttl_cache.py` and line 42, and
`reasoning_effort: "off"` answered without thinking. Each server gave the same text on all
three reps.

| Server | Same text as `ref-gpu1` (5 probes) | Decode, code and prose probes, t/s |
| --- | --- | ---: |
| `ref-gpu1` (GPU 1) | reference | 76.3–76.5 |
| `ref-gpu2` (GPU 2) | 5 of 5 | 74.9–75.2 |
| `pair`, `gpu1` / `gpu2`, both loaded | 5 of 5 each | 76.2–76.7 / 74.9–75.2 |
| `split` | 0 of 5 | 34.4–34.5 |
| `tensor` | 0 of 5 | 35.2–37.0 |

The decode column is one request at a time with thinking on, 1,085 to 1,765 generated tokens;
part 3 measures speed. `split` and `tensor` answers that differ, read:

- **Code** (with and without thinking): each is a correct sort-then-extend `merge_intervals`
  with three or four pytest tests, one of them for the empty list.
- **Prose**: 232 to 233 words each, with numbers and one analogy (a bridge, a highway, a
  water main).
- **Tool**: `split` makes the reference's two `run_command` calls (`ls && cat
  tests/test_ttl_cache.py`, then a `find`) after different thinking; `tensor` runs a `find`
  and then `read_file` on the test file.
- **Screenshot**: all three give test, file, line, 1 against 0, and blame `size()` counting
  entries whose TTL has passed or an inverted expiry comparison.

Why `split` and `tensor` differ from one card is not established: they spread the model over
two devices and also run 8 slots where the one-card servers run 1.

The summary as first written (`probes-summary.md`) hashed tool calls with llama.cpp's random
call ids and so marked every tool probe as different, the reference's own reps included.
`probe.py` at `2ae2512ad5cc` hashes names and arguments, and the table above uses it.

### Part 2: fit and heat

Run `20261209-p2-fit`, harness `186e1d143717`, 2026-12-09 19:55 to 22:31 UTC: `pair`, and
`split` and `tensor` at 4 and 8 slots, f16 KV, in three interleaved reps (15 cells). The fill
text was 1,887,409 bytes (sha256 `c4ef51250035df53…`). No thermal-guard trip. The runner then
restored `split` at 8 slots, and its env files matched the copy taken before the run.

All 78 fills reached full depth (129,779 to 129,917 prompt tokens), and all 18 image probes sent
after them passed. Maximum over the three reps, per card:

| Config | Slots | Outside VRAM, MiB, GPU 1 / GPU 2 | Fits | Prefill, all fills together, t/s | Junction, °C, GPU 1 / GPU 2 | Memory, °C, GPU 1 / GPU 2 | Hottest DIMM, °C |
| --- | ---: | --- | --- | ---: | --- | --- | ---: |
| `pair` | 1 per card | 0 / 0 | yes | 2,082–2,099 | 91 / 87 | 78 / 76 | 55 |
| `split` | 4 | 0 / 0 | yes | 1,435–1,440 | 87 / 84 | 72 / 70 | 55 |
| `split` | 8 | 0 / 0 | yes | 1,385–1,388 | 88 / 84 | 74 / 70 | 55 |
| `tensor` | 4 | 0 / 0 | yes | 1,200–1,222 | 90 / 87 | 80 / 76 | 56 |
| `tensor` | 8 | 1,250 / 0 | no | 1,157–1,180 | 91 / 86 | 80 / 74 | 58 |

Capacity at f16 by the fit criterion, of the slot counts tried: `split` 8, `tensor` 4, `pair` 1
per card.

- **Prefill** is every fill's prompt tokens divided by the time from sending them to the last
  reply (32 tokens each), one range over the three reps. It is cold 130K prefill with every
  slot busy, not the speed result. In `split` at 4 slots, rep 1, the request that finished its
  prompt first took 90 s for its 32 tokens (0.34 t/s) while the other slots were still filling.
- **`tensor` at 8 slots does not fit**, the same in all three reps. At the first sample after
  load, before any request, GPU 1 had 30,581 of 30,704 MiB in use and 971 MiB of its requested
  VRAM outside VRAM; that rose to 1,250 MiB during the fills. 971 MiB is the size of the vision
  encoder's compute buffer on `Vulkan0` in `split`'s load log (../README.md#memory). The
  `tensor` load log at default verbosity does not size buffers, so which buffer is outside is
  not established. GPU 2 had nothing outside.
- **Heat.** The hottest junction was 91 °C (GPU 1, `pair` and `tensor` at 8 slots), under the
  95 °C bar; memory peaked at 80 °C and the hottest DIMM at 58 °C, under 66 °C. Power held at
  251–254 W against the 250 W limit.
- **GTT.** In `pair` and `split`, each card's GTT grew by 1,024 MiB, as requested GTT with
  nothing outside VRAM, at the moment its server took the image request; in `tensor` it grew
  by 95 MiB. Every slot then held a 130K prompt, so the server gave the image request the
  least recently used slot, and its log shows the host-RAM prompt cache taking 3.4 GiB entries
  (`making room for prompt cache entry, removing oldest entry (size = 3428.806 MiB)`). Without
  the fills, a code request and two image requests on the restored `split` server took GPU 1's
  GTT from 2,219 to 2,271 MiB and GPU 2's from 15 to 63 MiB, so the 1,024 MiB goes with the
  slot that held a long prompt rather than with the image; a text request into such a slot was
  not tried. It stayed allocated until the server stopped.

### Part 3: speed

Run `20261210-p3-speed-rerun`, harness `a5b7db194869`, 2026-12-10 18:18 to 22:35 UTC, with its
last cell (`tensor` at 4 slots, rep 3) run again at 22:50 to 23:21 UTC from `d24950e2642b`
after a power cut (Deviations): `pair`, `split` at 4 and 8 slots and `tensor` at 4, f16,
thinking off, three interleaved reps (12 cells). Every server passed the no-reasoning check
before its cell. No thermal-guard trip. The runner then restored `split`, and its env files
matched the copy taken before the run.

All 1,964 session turns succeeded with no cache misses, and each cell's deepest turn reached
127,073 to 129,731 tokens. All 864 sweep requests succeeded. Agent sessions, one range over the three
reps:

| Config | Agents | Session wall, s | Output, all agents, t/s | Decode per turn, median, t/s | Decode by depth, t/s: 0–32K / 32–64K / 64–96K / 96K+ | Prefill, warm turns, t/s | Prefill, first turn, t/s |
| --- | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| `pair` | 2, one per card | 245–246 | 57.7–59.9 | 61.5 | 68.5–68.8 / 63.8–64.1 / 59.8–59.9 / 56.7–56.9 | 952–969 | 1,556–1,624 |
| `split` | 4 | 894–898 | 29.9–31.3 | 9.8–10.9 | 11.2–11.7 / 10.1–10.2 / 9.1–10.0 / 9.2–13.5 | 955–986 | 494–516 |
| `split` | 8 | 1,656–1,746 | 29.1–30.3 | 4.6–4.8 | 5.6–6.0 / 5.0–5.1 / 4.5–4.6 / 4.3–4.9 | 842–874 | 275–280 |
| `tensor` | 4 | 1,335–1,494 | 19.0–19.9 | 6.0–6.6 | 6.2–6.7 / 6.2–6.3 / 6.1–6.3 / 5.2–7.6 | 681–710 | 282–377 |

- **Output, all agents** is every session's output tokens divided by the cell's wall time, so
  it includes the turns' prefill. By the record's criterion, `split` gave 29.9–31.3 t/s at 4
  agents against `tensor`'s 19.0–19.9, and `split` is the only configuration run at 8 agents
  (29.1–30.3). `pair` serves 2 agents at 57.7–59.9.
- **Decode per turn** is each turn's reply tokens over its decode time, with the other
  sessions' turns, including their ~4.7K-token reads, running on the same server. `split`'s
  sessions decoded at 9.8–10.9 t/s with 4 agents; the sweep's 4 concurrent short requests on
  the same server decoded at 23.2–23.4.
- **Cut at cap.** A turn's reply can end at the preset's cap (160 or 512 tokens): 6–23 turns a
  cell in `pair`, 40–48 in `split` at 4, 74–89 in `split` at 8 and 31–47 in `tensor`. The table
  counts them like other turns.

Concurrency sweep, 512-token prompts and 128-token replies, 16 requests a point, one range over
the three reps. It ran right after each cell's sessions, so every slot still held a long
session context. `pair` sweeps both servers at once, so its in-flight count is twice each
server's point; with one slot per server, the requests queue.

| Config | In flight | Output, all requests, t/s | Decode p50, t/s | TTFT p50, s |
| --- | ---: | ---: | ---: | ---: |
| `pair` | 2 / 4 / 8 | 106.4–107.3 / 113.0–113.2 / 114.0–114.2 | 74.0–74.9 / 74.6–74.8 / 74.7–74.9 | 0.54 / 2.77–2.80 / 7.30–7.34 |
| `split` at 4 | 1 / 2 / 4 / 8 | 24.5–26.1 / 22.6–30.7 / 70.3–71.4 / 69.9–70.2 | 34.7 / 12.5–20.6 / 23.2–23.4 / 23.1–23.4 | 0.56–0.57 / 1.00–1.08 / 1.73–1.78 / 9.07–9.13 |
| `split` at 8 | 1 / 2 / 4 / 8 | 13.6–14.1 / 25.7–30.4 / 32.9–39.0 / 92.5–94.2 | 34.0–34.1 / 12.4–20.6 / 9.6–11.2 / 15.6–15.9 | 0.63–0.67 / 1.04–1.14 / 1.82–1.91 / 2.86–2.90 |
| `tensor` at 4 | 1 / 2 / 4 / 8 | 9.7–9.8 / 11.7–19.3 / 32.7–33.0 / 32.1–32.5 | 11.7 / 8.0–11.5 / 11.0–11.1 / 11.0 | 1.31–1.33 / 2.19–2.39 / 4.14–4.23 / 19.95–20.28 |

- **`tensor` decodes slower after the sessions.** The first request on the freshly started
  `tensor` server in rep 3 (the reasoning check, 10 tokens) decoded at 34.3 t/s, like part 1's
  35.2–37.0. In the sweep, after the sessions, its log shows 91 ms a token (10.9–11.0 t/s) with
  4 requests at once and 11.7 t/s with one; 518-token prompts took 2.3–3.3 s. `split`'s
  one-request decode in the sweep (34.0–34.7) matches its part 1 figure (34.4–34.5). The cause
  is not established.
- **Two requests at once** on `split` decoded at 12.4–12.5 t/s in four of six cells and 20.6 in
  the other two, below the 23.1–23.4 at four requests on `split` at 4 slots; not established
  why.

Heat and power, maximum over the three reps. CT 130's telemetry does not carry card power, so
the last column is the whole server at the wall, from the Athom power-monitoring plug it is
plugged into, as Home Assistant recorded it every 10 s:

| Config | Junction, °C, GPU 1 / GPU 2 | Memory, °C, GPU 1 / GPU 2 | Hottest DIMM, °C | Wall, W: mean per cell / max |
| --- | --- | --- | ---: | --- |
| `pair` | 88 / 83 | 80 / 76 | 55 | 557–577 / 688 |
| `split` at 4 | 79 / 76 | 66 / 62 | 54 | 359–360 / 526 |
| `split` at 8 | 81 / 77 | 68 / 64 | 54 | 356–367 / 556 |
| `tensor` at 4 | 78 / 76 | 64 / 62 | 53 | 339–346 / 617 |

### Part 4: q8_0 on `split`

Run `20261211-p4-q8`, 2026-12-11: the probes and the fit from harness `5d2781d61cb2`, 15:00 to
17:24 UTC, and the speed cells from `ad27c0b9d259` (`q8-speed`, Deviations), 17:25 to 19:54
UTC. q8_0 KV on `split`, the layout part 3 ranked first. No thermal-guard trip. After each
launch the runner restored `split`, and its env files matched the copy taken at the start.

**Probes.** Five probes on `ref-gpu1` (one card, f16), `split` at f16 and `splitq8` (q8_0), both
at 8 slots, in three interleaved reps, 45 requests. All 45 passed the checks of part 1. Each
server gave the same text on all three reps, and `ref-gpu1` and `split` at f16 gave part 1's
text. Every thinking probe at q8_0 ended and answered.

| Server | Same text as `ref-gpu1` (5 probes) | Decode, code and prose probes, t/s |
| --- | --- | ---: |
| `ref-gpu1` (GPU 1) | reference | 75.8–76.7 |
| `split`, f16 | 0 of 5, the same as part 1's `split` | 34.1–34.4 |
| `splitq8` | 0 of 5 | 33.9–34.1 |

`splitq8` answers, read:

- **Code**: a correct sort-then-extend `merge_intervals` with three pytest tests (the empty
  list; overlapping and touching intervals; unsorted input with a contained and a one-point
  interval), whose expected values check out by hand. Without thinking it is also correct,
  with three tests, but its test block does not import `merge_intervals`.
- **Prose**: 230 words (`split` at f16: 233), with numbers (8 DDR5-4800 channels, ~230 GB/s,
  13 cores to saturate them, the roofline formula) and one analogy (highway lanes).
- **Tool**: two `run_command` calls, as `split` at f16 makes: `ls -la && cat
  tests/test_ttl_cache.py 2>/dev/null`, then a `find`.
- **Screenshot**: test, file, line 42, 1 against 0, and blames an inverted or missing expiry
  comparison.

**Fit at 16 slots.** `split16q8`, two reps (Deviations), the fill text 1,916,798 bytes (sha256
`5225a1cf7a6bb671…`). Maximum over the reps, per card:

| Config | Slots | Outside VRAM, MiB, GPU 1 / GPU 2 | Fits | Prefill, all fills together, t/s | Junction, °C, GPU 1 / GPU 2 | Memory, °C, GPU 1 / GPU 2 | Hottest DIMM, °C |
| --- | ---: | --- | --- | ---: | --- | --- | ---: |
| `split`, q8_0 | 16 | 4,324 / 4,096 | no | 180 | 75 / 66 | 58 / 48 | 55 |

- At the first sample after load, before any request, 4,043 MiB of GPU 1's requested VRAM and
  4,096 MiB of GPU 2's were outside VRAM; part 2's `split` at 8 slots, f16, had none.
- In each rep 5 of the 16 cold fills finished within the client's one-hour timeout, at 61–264
  t/s each and 180 t/s together, against 1,385–1,388 t/s together for `split` at 8 slots, f16.
  The other 11 timed out. The image probe after them passed in both reps, decoding at 30.7–30.8
  t/s, with the same answer both times.
- The server drew 309–310 W on average at the wall during the fills, 498 W at most.
- Slot counts between 8 and 16 were not tried, and the speed cells did not sample residency.

**Speed.** `split4q8` and `split8q8`, thinking off, three interleaved reps (6 cells). Every
server passed the no-reasoning check before its cell. All 1,287 session turns succeeded with no
cache misses, and each cell's deepest turn reached 128,526 to 129,836 tokens. All 384 sweep
requests succeeded. Agent sessions, one range over the three reps, with part 3's f16 rows:

| Config | Agents | Session wall, s | Output, all agents, t/s | Decode per turn, median, t/s | Decode by depth, t/s: 0–32K / 32–64K / 64–96K / 96K+ | Prefill, warm turns, t/s | Prefill, first turn, t/s |
| --- | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| `split`, q8_0 | 4 | 811–891 | 30.9–32.6 | 9.9–10.8 | 11.3–11.7 / 10.0–10.1 / 8.7–9.9 / 9.5–11.8 | 928–950 | 488–500 |
| `split`, f16 (part 3) | 4 | 894–898 | 29.9–31.3 | 9.8–10.9 | 11.2–11.7 / 10.1–10.2 / 9.1–10.0 / 9.2–13.5 | 955–986 | 494–516 |
| `split`, q8_0 | 8 | 1,538–1,586 | 31.9–32.9 | 4.9–5.2 | 5.8–5.9 / 5.2 / 4.7–4.8 / 4.9–5.5 | 822–891 | 289–300 |
| `split`, f16 (part 3) | 8 | 1,656–1,746 | 29.1–30.3 | 4.6–4.8 | 5.6–6.0 / 5.0–5.1 / 4.5–4.6 / 4.3–4.9 | 842–874 | 275–280 |

- At 8 agents, q8_0's sessions finished in 1,538–1,586 s against f16's 1,656–1,746, and output
  over all agents was 31.9–32.9 t/s against 29.1–30.3. At 4 agents the two ranges overlap
  (30.9–32.6 against 29.9–31.3), and warm-turn prefill was 928–950 t/s against 955–986.
- Cut at cap: 34–45 turns a cell at 4 agents and 71–93 at 8 (f16: 40–48 and 74–89).
- The f16 rows ran the day before, on the same binary, model and settings.

Concurrency sweep, as in part 3:

| Config | In flight | Output, all requests, t/s | Decode p50, t/s | TTFT p50, s |
| --- | ---: | ---: | ---: | ---: |
| `split`, q8_0, at 4 | 1 / 2 / 4 / 8 | 28.4–29.1 / 30.3–47.8 / 70.7–71.0 / 70.0–70.7 | 34.3–34.4 / 20.4–28.9 / 23.3–23.4 / 23.3–23.4 | 0.56–0.58 / 0.91–1.05 / 1.72–1.77 / 9.05–9.09 |
| `split`, q8_0, at 8 | 1 / 2 / 4 / 8 | 19.0–19.1 / 25.6–37.0 / 38.4–69.5 / 91.8–92.9 | 33.6–33.8 / 12.2–28.5 / 11.1–23.0 / 15.5–15.7 | 0.66–0.68 / 0.95–1.11 / 1.81–1.92 / 2.85–3.02 |

- **One request at a time**, decode p50 (33.6–34.4 t/s) and TTFT p50 match f16's, but output
  over all requests was 28.4–29.1 t/s at 4 slots and 19.0–19.1 at 8, against 24.5–26.1 and
  13.6–14.1. The difference is in the slowest first tokens: TTFT p95 0.82–0.85 s at 4 slots
  against f16's 3.34–6.05 s, and 8.92–9.21 s at 8 slots against 15.84–16.04 s. The cause is not
  established.
- **Two and four in flight** varied between reps, as in part 3: two requests decoded at 20.4–28.9
  t/s at 4 slots and 12.2–28.5 at 8; at 8 slots, four requests decoded at 23.0 in rep 3 and 11.1
  in reps 1 and 2.

Heat and power, maximum over the three reps, read as in part 3:

| Config | Junction, °C, GPU 1 / GPU 2 | Memory, °C, GPU 1 / GPU 2 | Hottest DIMM, °C | Wall, W: mean per cell / max |
| --- | --- | --- | ---: | --- |
| `split`, q8_0, at 4 | 79 / 75 | 64 / 62 | 53 | 371–375 / 513 |
| `split`, q8_0, at 8 | 80 / 77 | 66 / 64 | 54 | 380–389 / 556 |

The mean wall draw was 11–33 W above part 3's f16 cells (359–360 and 356–367 W), on a
different day.

### Part 5: speculative decoding

Run `20261211-p5-spec`, harness `b26472ea4e8b`, from 20:40 UTC on 2026-12-11 to a power cut at
00:44 UTC on 2026-12-12, in the second 8-agent cell. The owner then ended the test, so the
8-agent stage has one full cell (Deviations). Configuration: `split` at 8 slots, q8_0 KV. No
thermal-guard trip. The runner could not restore `split` after the cut. After boot, CT 130's
five env files were restored from the run's copy and checked against it with `cmp`; `split`
then started and answered.

The drafters are the model's own MTP head (`mtpN`) and the DFlash 2 drafter (`dflashN`), where N
is `--spec-draft-n-max`. `spec.py` requests have thinking off, 512-token replies and no prompt
cache. The tables give "one request" (one at a time, greedy) and "two at once" (both streams'
total), each for the code, prose and JSON prompts. From `capture-env.sh`, each arm runs
part 1's `split` command with `--parallel 8 --cache-type-k q8_0 --cache-type-v q8_0` and, for
the drafters, `--spec-type draft-mtp --spec-draft-n-max N` or `--spec-type draft-dflash2 -md
/models/hf/Qwen4-35B-A3B-GGUF/MTP/dflash-Qwen4-35B-A3B-Q8_0.gguf -ctkd q8_0 -ctvd q8_0
--spec-draft-n-max N` appended.

**Scan**, one rep per length:

| Arm | One request, t/s | Two at once, t/s | Accepted | Outside VRAM, MiB, GPU 1 / GPU 2 |
| --- | --- | --- | ---: | --- |
| `nospec` | 33.8 / 33.9 / 34.0 | 55.8 / 55.6 / 55.4 | - | 0 / 0 |
| `mtp1` | 44.6 / 41.6 / 46.6 | 71.2 / 63.9 / 68.7 | 86% | 0 / 2,631 |
| `mtp2` | 51.8 / 48.0 / 55.8 | 76.5 / 65.1 / 79.2 | 76% | 0 / 2,631 |
| `mtp3` | 54.0 / 46.2 / 64.4 | 65.3 / 58.8 / 76.5 | 66% | 0 / 1,639 |
| `mtp4` | 49.7 / 45.7 / 64.2 | 40.4 / 35.9 / 50.5 | 59% | 0 / 2,663 |
| `mtp5` | 48.6 / 44.5 / 72.6 | 41.0 / 35.4 / 55.9 | 54% | 0 / 1,639 |
| `mtp6` | 45.8 / 40.1 / 67.1 | 44.5 / 31.5 / 57.4 | 46% | 0 / 2,631 |
| `mtp7` | 43.9 / 36.5 / 65.3 | 37.5 / 32.2 / 56.0 | 40% | 0 / 2,631 |
| `dflash1` | 40.0 / 37.0 / 39.4 | 58.4 / 56.1 / 62.5 | 70% | 0 / 0 |
| `dflash2` | 44.8 / 39.7 / 45.1 | 65.5 / 57.8 / 62.0 | 56% | 0 / 0 |
| `dflash3` | 45.5 / 39.9 / 49.5 | 58.1 / 52.7 / 61.0 | 42% | 0 / 0 |
| `dflash4` | 45.0 / 38.3 / 49.7 | 31.5 / 27.3 / 34.4 | 37% | 0 / 0 |
| `dflash5` | 44.1 / 38.4 / 49.1 | 29.9 / 27.0 / 37.2 | 32% | 0 / 0 |
| `dflash6` | 38.3 / 35.3 / 45.2 | 32.4 / 26.1 / 36.7 | 27% | 0 / 0 |
| `dflash7` | 36.3 / 31.2 / 42.8 | 30.2 / 28.2 / 34.3 | 22% | 0 / 0 |

Both scans scored length 3 best and stopped at 7, so the timing ran lengths 2 to 4 of each.

**Timing**, three interleaved reps, one range over the reps:

| Arm | One request, t/s | Two at once, t/s | Deep decode, 16K / 64K, t/s | Deep prefill, 16K / 64K, t/s | Accepted | Outside VRAM, MiB, GPU 1 / GPU 2 |
| --- | --- | --- | --- | --- | ---: | --- |
| `nospec` | 33.8–33.9 / 33.8–33.9 / 33.9–34.0 | 55.0–55.5 / 55.1–55.5 / 55.7–56.1 | 30.3 / 27.8–28.1 | 2,160–2,167 / 1,986–2,014 | - | 0 / 0 |
| `mtp2` | 52.9–54.1 / 46.7–47.6 / 55.0–56.6 | 71.5–77.0 / 63.9–66.2 / 75.4–85.6 | 47.9–49.7 / 41.7–44.3 | 999–1,024 / 901–902 | 77% | 0 / 2,631 |
| `mtp3` | 52.0–52.8 / 45.3–46.9 / 60.3–62.1 | 63.8–70.3 / 56.7–60.7 / 82.2–84.8 | 48.7–54.5 / 39.3–46.5 | 969–972 / 862–863 | 68% | 0 / 2,663 |
| `mtp4` | 51.4–52.7 / 43.5–45.5 / 63.1–66.4 | 38.9–41.8 / 32.8–35.0 / 49.2–51.5 | 47.1–52.3 / 43.3–46.7 | 964–970 / 859–863 | 60% | 0 / 2,663 |
| `dflash2` | 44.7–44.9 / 38.1–38.7 / 45.0–46.2 | 59.1–62.7 / 55.0–55.8 / 64.6–66.6 | 32.8–35.8 / 30.7–35.2 | 1,870–1,881 / 1,665–1,671 | 53% | 0 / 0 |
| `dflash3` | 45.5–46.1 / 38.6–39.6 / 47.9–49.5 | 57.6–58.7 / 48.4–50.8 / 66.2–67.3 | 34.4–36.7 / 32.5–35.6 | 1,873–1,878 / 1,650–1,674 | 42% | 0 / 0 |
| `dflash4` | 44.9–45.6 / 38.3–39.2 / 48.0–49.0 | 27.9–31.2 / 25.4–26.9 / 32.9–34.5 | 32.9–35.9 / 30.4–34.2 | 1,806–1,885 / 1,661–1,678 | 34% | 0 / 0 |

- **One request.** MTP at lengths 2 to 4 decoded at 1.5–1.6× `nospec` on code, 1.3–1.4× on
  prose and 1.6–2.0× on JSON. DFlash 2 decoded at 1.3× on code, 1.1–1.2× on prose and 1.3–1.5×
  on JSON. With the GGUF's default sampling the ranges were wider and overlapped these (the
  run's `spec-summary.md`).
- **Two at once.** Length 2 stayed above `nospec` on every prompt with both drafters, except
  DFlash 2 on prose (55.0–55.8, against 55.1–55.5). At length 3, MTP stayed above `nospec` and
  DFlash 2 fell below it on prose (48.4–50.8). Length 4 was below `nospec` on every
  prompt with both drafters: MTP at 33–52 t/s, DFlash 2 at 25–35.
- **Deep contexts.** With MTP, decode at 16K and 64K was 1.4–1.8× `nospec`, but prefill was
  43–47% of `nospec`'s. With DFlash 2, decode was 1.1–1.3× and prefill 82–87%.
- **Outside VRAM.** In every MTP arm, scan and timing, 1,639–2,663 MiB of GPU 2's VRAM request
  sat outside VRAM. `nospec` and every DFlash 2 arm had none. It is not established whether
  MTP's prefill loss comes from this or from MTP's own pass over the prompt.

**Probes.** Five output probes on each timed arm in each rep, thinking on as in part 1: 105
requests. All passed part 1's checks. Each arm gave the same text on all three reps. `nospec`
gave exactly part 4's `splitq8` text on all five probes, a day later. No drafter arm gave
`nospec`'s text. At the same length, MTP and DFlash 2 often gave the same text: the
no-thinking code at every length, the tool calls at every length, the screenshot answer at 2
and 4, and the prose at 4. The answers, read and run:

- **Code**, with and without thinking: 11 distinct answers. Each function returned the same
  result as a reference merge on 3,000 random interval lists. Each answer's three pytest tests,
  one for the empty list, passed against its own function; they were run in CT 130 with a
  minimal pytest stand-in. As in part 4, the no-thinking answers' tests do not import the
  function, and neither do `mtp3`'s code answer's.
- **Prose**: under 250 words each, 10–18 words longer than `nospec`'s, each with a numbers
  section and an analogy.
- **Tool**: two calls each. `nospec` lists the folder and `cat`s the test file, then runs a
  `find`, as in part 4. Lengths 2 and 3 `read_file` the test, then `ls` and `git log`.
  Length 4 searches `/` for the test file, then runs `pwd; ls -la`.
- **Screenshot**: every arm names `test_expiry`, the file, line 42 and 1 against 0, and blames
  `size()` for counting expired entries. The drafter arms used 417–590 tokens, against
  `nospec`'s 1,053.

**Speed at 8 agents.** `nospec` rep 1 finished. `mtp4` rep 1 lost power after 227 turns, the
last ending 1,890 s in; its turns are in the run's `partial/` and were tabulated with
`speed.py`. No other cell ran (Deviations).

| Config | Turns ok / errors | Cache misses | Wall, s | Output, all agents, t/s | Decode per turn, median, t/s | Decode by depth, t/s: 0–32K / 32–64K / 64–96K / 96K+ | Prefill, warm turns, t/s | Prefill, first turn, t/s | Accepted | Outside VRAM, MiB, GPU 1 / GPU 2 |
| --- | --- | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | --- |
| `nospec` | 282 / 0 | 0 | 1,592 | 31.4 | 5.0 | 5.8 / 5.1 / 4.7 / 4.8 | 866 | 295 | - | 0 / 0 |
| `mtp4`, cut | 227 / 0 | 0 | 1,890 when cut | 21.1 | 3.2 | 3.7 / 3.3 / 3.2 / 2.6 | 337 | 143 | 70% | 0 / 2,663 |

- `nospec` came close to part 4's `split8q8`: 1,592 s against 1,538–1,586, and 31.4 t/s against
  31.9–32.9. Its deepest turn reached 129,605 tokens, and 87 turns were cut at the reply cap.
  Its sweep at 1, 2, 4 and 8 in flight gave 18.7, 29.9, 38.2 and 92.4 t/s over all requests,
  and decode p50 of 33.4, 20.3, 11.0 and 15.5.
- `mtp4` finished 199 turns in the 1,592 s that `nospec` took for all 282. Over the turns it
  finished, it gave two-thirds of `nospec`'s output and decode, and 39% of its warm-turn
  prefill. It got as deep as 113,921 tokens.

**Heat and power.** For these arms CT 130's telemetry ran only in the speed cells, so junction
temperatures come from the blower controller's log, which logs a line when its readings
change. Wall power is from the server's plug, as in part 3.

| Stage and arms | Junction, °C, GPU 1 / GPU 2 | Wall, W: mean per arm / max |
| --- | --- | --- |
| Scan, all arms | 46–57 / 46–55 | 236–280 / 311 |
| Timing, `nospec` | 83 / 80 | 289–296 / 714 |
| Timing, MTP 2–4 | 73–77 / 74–77 | 309–319 / 506 |
| Timing, DFlash 2 at 2–4 | 80–81 / 77–78 | 298–309 / 625 |
| 8 agents, `nospec` | 79 / 77 | 381 / 540 |
| 8 agents, `mtp4` (cut) | 75 / 74 | 385 / 471 |

In the `nospec` speed cell, CT 130's telemetry read junction 80 / 77 °C, memory 66 / 62 °C
and a hottest DIMM of 54 °C, the same as part 4's `split8q8`.

## Deviations

- Part 1's first launch (harness `6f2a086e1ce5`) stopped before any configuration: the runner
  passed the cards to the thermal guard through a read-only variable, the guard did not start,
  and the runner restored `split` and exited. Fixed in `1387bd40d37b`; that launch is not
  counted (`20261209-p1-outputs-aborted-guard`).
- Added before part 2: `fit` builds its fill text from the staged harness, since
  `../spec-ab/deep-context.txt` is not tracked and so never staged.
- Added after part 2: one code and two image probes on the restored live `split` server
  (`/root/qwen4-runs/20261209-p2-gtt-check/`), reading each card's GTT before and after, to
  place part 2's GTT growth. All three passed.
- Added before part 3: `push-harness.sh` stages `bench-runner/` as well as `pro-v620/`, so
  CT 200 and the telemetry wrapper run from the same commit as the runner; the speed part's
  details (one suite rep a cell, the `pair` sweep on both servers at once, the reasoning check)
  are in the Method above.
- Part 3's first launch (harness `11d78a6eb84c`) stopped at its first cell, before any request:
  the runner passed CT 200's id to the telemetry wrapper as a prefix assignment to a
  read-only variable. It restored `split` and exited; that launch is not counted
  (`20261210-p3-speed-aborted-readonly`).
- Part 3's first run (`20261210-p3-speed`, harness `a5b7db194869`, from 15:15 UTC) lost power
  in rep 1's `tensor` cell: the server's power-monitoring plug last read 16:35:24 UTC (466 W),
  and the plug itself restarted when power returned at 18:08 UTC. The owner reset the GFCI
  outlet the server and its network relay are on. Its three finished cells and the 113
  `tensor` turns are kept (`20261210-p3-speed-power-loss`), not counted. CT 130 had booted
  `split` with the test's env; it was restored from the run's copy before the rerun.
- The rerun started at 18:18 UTC. At 18:18–18:22 UTC the network relay lost its route to the
  house gateway until its watchdog restarted it; traffic between CT 200 and CT 130 stays on
  the host, and the BMC samples came every 10 s throughout.
- The rerun lost power in its last cell, rep 3 `tensor`: last plug reading 22:35:02 UTC
  (396 W), and the owner reset the same GFCI outlet within about a minute. Both cuts came in
  `tensor` cells: 2 of the 5 run that day, against none of the 12 others, and none of part 2's
  six `tensor` cells on 2026-12-09; `tensor` showed the lowest power factor at the plug (0.55,
  against 0.66–0.79 for the others) at no more draw than `pair`. The cut cell's 40 turns are
  in the run's `partial/`. The runner gained `CELLS=<config>:<rep>` (`d24950e2642b`), and rep
  3 `tensor` ran alone into the same run directory, after a cold boot and an idle host instead
  of after rep 3 `split` at 8 slots.
- Card power, listed under Telemetry, is not in CT 130's telemetry; part 3 quotes the server's
  draw at the wall instead.
- Added before part 4: `q8` runs on `split`, the layout part 3 ranked first by the record's
  criterion. Probes: `ref-gpu1` and `split` at f16 and `splitq8` (q8_0, 8 slots), three
  interleaved reps, thinking at the model's default. Fit: `split16q8` (16 slots, twice part 2's
  `split` capacity), three reps. Speed: `split4q8` and `split8q8`, and `split16q8` (sweep up
  to 16) only when every fit rep passed (`fit.py summarize --require`). The f16 speed it is
  compared with is part 3's, on the same binary, model and settings; part 4 runs no f16 speed
  cell.
- Part 4's fit stopped after rep 2, at the owner's request. In rep 1, each card held about
  4 GiB less VRAM than `split16q8` requested from load on, and 11 of the 16 fills timed out at
  the client's one hour; rep 2 showed the same shortfall at load. The runner gained `q8-speed`,
  which runs part 4's speed alone into the same run directory, so the fit summary covers two
  reps.
- Added before part 5: `spec` runs on `split` at 8 slots with q8_0 KV, which part 4 ranked first
  by the record's criterion, as the owner chose on 2026-12-11. The DFlash 2 drafter
  (`MTP/dflash-Qwen4-35B-A3B-Q8_0.gguf`, 0.43 GB, block size 8) was downloaded at the pinned
  revision and added to `create-lxc-qwen4.sh`; it runs with `-md`, `--spec-type draft-dflash2`
  and q8_0 drafter KV. MTP runs from the model file with `--spec-type draft-mtp`.
  `pro-v620/qwen4/spec.py` sends, thinking off, 512 output tokens and no prompt cache: code,
  prose and JSON prompts one at a time, greedy and with the GGUF's sampling; two at once per
  class; and, when timing, cold 16K and 64K contexts. The scan runs each draft length from 1,
  one rep each, until two lengths in a row score under 95% of the best (the score is the mean
  one-request decode), or to 8. Timing runs the control (`nospec`) and each drafter's best
  length and its neighbours in three interleaved reps, the order rotated each rep, each with
  the five output probes (thinking on) compared with `nospec`. Speed runs the agent sessions
  and sweep at 8 slots for `nospec` and each drafter's best timed length, three reps. Every
  arm and speed cell samples residency. Expected duration: about nine hours.
- Part 5's speed stage started with `nospec` and the arms its rule picked, `mtp4` and `dflash4`,
  the highest mean one-request decode. In the timing, both had decoded slower than `nospec` with
  two requests at once (two-request totals 33–52 and 25–35 t/s, against 55–56), and length 2 had
  not (64–86 and 55–67). `nospec` rep 1 finished; `mtp4` rep 1 was cut by power (below). The
  owner chose on 2026-12-11 to run the 8-agent cells at length 2 instead. The runner gained
  `spec-speed`, which runs part 5's speed alone into the same run directory, and `SPEED_ARMS`,
  which names its drafter arms. It did not run: the owner ended the test after the power cut.
- Part 5 lost power in `mtp4` rep 1's agent sessions, after 227 turns, the last ending 1,890 s
  in at 00:44:10 UTC on 2026-12-12. The server's plug last read 00:44:08 UTC (414 W) and was
  unavailable from 00:46:14 UTC, the third cut on the same GFCI outlet and the first outside a
  `tensor` cell. The owner reset the outlet, and pve booted at 01:01 UTC. The owner then ended
  the test: `mtp4` and `dflash4` reps 2 and 3, `nospec` reps 2 and 3, and the length-2 cells
  were not run. The cut left a broken last line in `mtp4`'s residency file; `spec.py
  summarize` now skips lines that do not parse.

## Conclusion

Measured on CT 130 from 2026-12-09 to 2026-12-11: llama.cpp b13101 (Vulkan), UD-Q4_K_XL, vision
on, both V620s.

- **Output.** Every configuration and drafter passed the probes. Answers that differ from the
  one-card reference were read and judged correct; part 5 also ran its code answers.
- **Capacity at 128K a slot**: `split` 8 at f16 and at q8_0, where 16 at q8_0 does not fit
  (about 4 GiB a card outside VRAM); `tensor` 4; `pair` 1 per card.
- **By the record's criterion**, `split` ranked first: 29.9–31.3 t/s over all agents at 4
  agents and 29.1–30.3 at 8 at f16, and 30.9–32.6 and 31.9–32.9 at q8_0. One request decodes
  at 33.9–34.4 t/s on `split` and 75.8–76.7 on one card alone (`ref-gpu1`).
- **Speculative decoding** on `split`, q8_0, 8 slots: MTP raised one request's decode to 43–66
  t/s and DFlash 2 to 38–50, from 34. At length 4, two requests at once ran slower than
  without a drafter. MTP's prefill was 43–47% of `nospec`'s, with 1.6–2.6 GiB of GPU 2's
  request outside VRAM. At 8 agents, MTP at length 4 gave two-thirds of `nospec`'s output
  (one cut cell). Length 2 at 8 agents was not measured.
- **Heat** stayed under the bars: junction at most 91 °C, hottest DIMM at most 58 °C. The GFCI
  outlet the server is on cut power three times under load; the plug's last readings before the
  cuts were 466, 396 and 414 W.

On these speeds, the owner decided on 2026-12-11 not to serve Qwen4 on two cards for now.
