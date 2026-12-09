# Qwen4-35B-A3B on CT 130

CT 130 `qwen4` runs Qwen4-35B-A3B on llama.cpp's prebuilt Vulkan release, for coding agents
across both V620s. Nothing is deployed yet: the layout, KV type and slot count come from the
test in [runs/](runs/).

| Item | Value |
| --- | --- |
| Model | `unsloth/Qwen4-35B-A3B-GGUF` UD-Q4_K_XL at revision `3260a77d`, with `mmproj-F16.gguf` |
| Engine | llama.cpp `b13101`, Vulkan (RADV, Mesa from the kisak PPA) |
| API | `qwen4-35b-a3b` on `:1234` (layouts `split` and `tensor`), or `:1235` and `:1236` (layout `pair`) |
| Container | unprivileged, 16 cores; `/models` read-only, `/models-dev` writable |

## Model

A 35B-total, ~3.8B-active MoE with image and video input; thinking on by default
(`reasoning_effort` `high`). Only 10 of its 40 layers keep a KV cache, so the cache is about
20.6 KiB per token at f16 (derived from `config.json`, not measured). Notes, benchmarks and
open llama.cpp bugs: the knowledge base's `local-ai-models/qwen4-35b-a3b.md`.

Unsloth's UD-Q4_K_XL is two files, read from their headers on 2026-12-09:

| File | Holds | Size |
| --- | --- | ---: |
| `-00001-of-00002` | the model and its MTP head (block 40): experts Q4_K/Q5_K (gate, up) and Q5_K/Q6_K (down), attention Q8_0 | 24.72 GB |
| `-00002-of-00002` | the n-gram table `per_layer_token_embd` only, IQ4_NL; llama.cpp's default lazy mode reads it from disk | 11.52 GB |
| `mmproj-F16.gguf` | the vision projector | 0.90 GB |

## Deploy

On the Proxmox host, from this directory:

```bash
./create-lxc-qwen4.sh              # downloads the model into the store, creates CT 130 without a card
../ds41/ds41-host.sh take 130      # both cards to CT 130; CT 125-128 stopped, autostart off
pct exec 130 -- qwen4-layout split # or tensor, pair, off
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
| `pair` | `gpu0` on `:1235`, `gpu1` on `:1236` | one each |

Every server passes `--fit off`, `--no-kv-unified` (each slot keeps `CTX_PER_SLOT` tokens),
`--image-max-tokens 8192` and `--reasoning-format deepseek`, which returns thinking in
`reasoning_content`. `VulkanN` numbering is RADV's; read which card a server uses from each
card's VRAM on the host (`ds41-host.sh status`).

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

## Test records

- [2026-12-09 serving agents on two cards](runs/2026-12-09-agent-serving.md): layouts, KV
  type and slots. Planned.
