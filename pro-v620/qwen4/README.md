# Qwen4-35B-A3B on CT 130

CT 130 `qwen4` runs Qwen4-35B-A3B on llama.cpp's prebuilt Vulkan release, for coding agents
across both V620s. It held both cards from 2026-12-09 to 2026-12-12 for its
[agent-serving test](runs/2026-12-09-agent-serving.md) and is stopped, autostart off, with the
`split` layout enabled as provisioned (8 slots of 128K tokens, f16 KV); `ds41-host.sh take 130`
gives it the cards back. The layout, KV type and slot count come from the test in
[runs/](runs/).

| Item | Value |
| --- | --- |
| Model | `unsloth/Qwen4-35B-A3B-GGUF` UD-Q4_K_XL at revision `3260a77d`, with `mmproj-F16.gguf` |
| Engine | llama.cpp `b13101`, Vulkan (RADV, Mesa from the kisak PPA) |
| API | `qwen4-35b-a3b` on `:1234` (layouts `split` and `tensor`), or `:1235` and `:1236` (layout `pair`) |
| Container | unprivileged, 16 cores; `/models` read-only, `/models-dev` writable |

## Model

A 35B-total, ~3.8B-active MoE with image and video input; thinking on by default
(`reasoning_effort` `high`). Only 10 of its 40 layers keep a KV cache: at f16, 20 KiB per
token for keys and values plus 5 KiB for the sparse-attention indexer's keys ([Memory](#memory)).
Notes, benchmarks and open llama.cpp bugs: the knowledge base's
`local-ai-models/qwen4-35b-a3b.md`.

Unsloth's UD-Q4_K_XL is two files, read from their headers on 2026-12-09, and the speculative
drafter is a third:

| File | Holds | Size |
| --- | --- | ---: |
| `-00001-of-00002` | the model and its MTP head (block 40): experts Q4_K/Q5_K (gate, up) and Q5_K/Q6_K (down), attention Q8_0 | 24.72 GB |
| `-00002-of-00002` | the n-gram table `per_layer_token_embd` only, IQ4_NL; llama.cpp's default lazy mode reads it from disk | 11.52 GB |
| `mmproj-F16.gguf` | the vision projector | 0.90 GB |
| `MTP/dflash-Qwen4-35B-A3B-Q8_0.gguf` | the DFlash 2 drafter (RadixArk's, converted by Unsloth): 5 layers, block size 8, a 2,048-token sliding window | 0.43 GB |

## Deploy

On the Proxmox host, from this directory:

```bash
./create-lxc-qwen4.sh              # downloads the model into the store, creates CT 130 without a card
../ds41/ds41-host.sh take 130      # both cards to CT 130; CT 125-128 stopped, autostart off
pct exec 130 -- /usr/local/bin/qwen4-layout split # or tensor, pair, off
```

`take 130` points the thermal watchdog at `130:@container` for both cards: a trip stops the
container. `ds41-host.sh take 125` gives the cards back to DeepSeek and stops CT 130.

## Layouts

`qwen4-layout` starts one set of `qwen4@<server>` units and enables them at boot; the others
are stopped and disabled. Each server's settings are in `/etc/qwen4/<server>.env` (port,
devices, split mode, slots, tokens per slot, KV type, vision encoder placement, extra flags);
the model is in `/etc/qwen4/common.env`. A server refuses to start when llama.cpp does not list
a Vulkan device it names.

| Layout | Servers | Cards |
| --- | --- | --- |
| `split` | `split` on `:1234` | both, layers split between them (`--split-mode layer`) |
| `tensor` | `tensor` on `:1234` | both, tensors split between them (`--split-mode tensor`, experimental in llama.cpp) |
| `pair` | `gpu1` on `:1235`, `gpu2` on `:1236` | GPU 1 and GPU 2 |

Every server passes `--fit off`, `--no-kv-unified` (each slot keeps `CTX_PER_SLOT` tokens),
`--image-max-tokens 8192` and `--reasoning-format deepseek`, which returns thinking in
`reasoning_content`. RADV numbers the cards by PCI bus: `Vulkan0` is GPU 1 (`0000:03:00.0`) and
`Vulkan1` is GPU 2 (`0000:83:00.0`). On 2026-12-09 the difference between llama.cpp's buffers on
the two devices matched the difference between the cards' VRAM in use to the MiB.

## Memory

The `split` layout as provisioned (8 slots × 128K, f16 KV, `--ubatch-size 1024`, the vision
encoder on `Vulkan0`), from llama.cpp `b13101`'s load log at `-lv 4` on 2026-12-09, in MiB:

| Buffer | GPU 1 (`Vulkan0`) | GPU 2 (`Vulkan1`) | Host |
| --- | ---: | ---: | ---: |
| Model | 10,943 | 11,781 | 273, and 10,987 mapped from the n-gram shard |
| KV, keys and values | 10,240 | 10,240 | |
| KV, indexer keys | 2,560 | 2,560 | |
| Recurrent state | 270 | 235 | |
| Compute | 4,065 | 4,209 | 2,197 pinned (`Vulkan_Host`) |
| Vision encoder compute | 971 | | 98 |

The log does not size the vision encoder's weights (`mmproj-F16.gguf`, 0.90 GB). After a
thinking-on code request, a tool call and an image request, which all answered correctly, the
host read 29,954 MiB of VRAM in use on GPU 1 and 29,071 MiB on GPU 2, of 30,704 MiB. Each card's
requested VRAM was resident (`/proc/<pid>/fdinfo`). GPU 1's 2,252 MiB of GTT is the pinned
`Vulkan_Host` compute buffer, which llama.cpp requests in GTT; it is not spill.

When every slot held a 130K-token prompt and an image request took one of them, the server
moved the old prompt into its host-RAM prompt cache (3.4 GiB an entry), and each card's GTT
grew by 1,024 MiB in the `split` and `pair` layouts (95 MiB in `tensor`). It is requested GTT
with nothing outside VRAM, and it stayed until the server stopped
([part 2](runs/2026-12-09-agent-serving.md#part-2-fit-and-heat)).

## Clients

Agents should send each conversation to the same server: llama.cpp reuses a prompt only in the
slot that holds it. In the `pair` layout that means pinning each agent to one port.

Qwen Code treats any `qwen4*` model id as having a 1M-token window and, for an id other than
`qwen4-max`, text-only input. Set both in its `modelProviders` entry:

```json
"generationConfig": {
  "contextWindowSize": 131072,
  "modalities": { "image": true }
}
```

## Test tools

`agent-serving-test.sh <part>` runs one part of the agent-serving test on the host.
`probe.py` sends its output probes, `fit.py` its 128K fills, `spec.py` the speculative decoding
passes, and `speed-cell.sh` runs a speed cell inside CT 200; `fit.py summarize`, `spec.py
summarize` and `speed.py` tabulate them. `CELLS=<config>:<rep>` reruns single speed cells into a
run cut short. Part `q8-speed`, with part 4's `RUN_ID`, runs that part's speed after a fit
stopped early, and part `spec-speed`, with part 5's, that part's speed, its drafter arms named by
`SPEED_ARMS="mtp2 dflash2"`. A rerun into a run keeps that run's saved copy of `/etc/qwen4` and
refuses to start until `/etc/qwen4` matches it, since a power cut leaves a cell's settings
behind. [The record](runs/2026-12-09-agent-serving.md#method) says what each part does.
`fixtures/terminal-failure.png` is the image probe's screenshot, rendered from
`terminal-failure.txt` by `render-text.js` on macOS.

## Test records

- [2026-12-09 serving agents on two cards](runs/2026-12-09-agent-serving.md): layouts, KV
  type, slots and speculative decoding. Done 2026-12-11; part 5's 8-agent stage ended early,
  after a power cut.
