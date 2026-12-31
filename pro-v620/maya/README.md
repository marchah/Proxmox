# Project Maya for GLM-5.3-Flash on CT 123

[Project Maya](https://github.com/mw00/project-maya) (MIT) is an inference engine built for one
model, GLM-5.3-Flash. Its engine started from [Strata](../strata/README.md)'s and was rewritten for
this model. It splits the routed experts into three tiers: VRAM, page-locked RAM and the SSD. The
VRAM tier follows the conversation, and a CPU lane computes RAM-tier experts while the GPU works.
On two cards it splits the layers, and the second card runs the model's MTP block. On AMD it runs
through HIP (ROCm). RDNA2 (`gfx1030`) is accepted as experimental; the project has not validated
it on a card.

Maya v1.1.15, built for gfx1030 on ROCm 10.0, ran in CT 123 beside llama.cpp and Strata for the
GLM-5.3-Flash test records ([glm53-flash](../glm53-flash/README.md#test-records)). CT 123 was
removed on 2026-12-03 and GLM-5.3-Flash is not deployed. This page keeps the settings and what
was learned; the installer, launcher and quality gate are in git at
[`65b5e78`](https://github.com/marchah/Proxmox/tree/65b5e78/pro-v620/maya). A newer Maya runs DeepSeek-V4.1-Flash in CT 128
([ds41](../ds41/README.md#project-maya-ct-127-ct-128)).

The engine reads the GGUF shards from its pack's parent folder, so the pack lives beside them.
For UD-Q4_K_XL that folder held links to llama.cpp's shards, which kept the pack out of
llama.cpp's folder.

## Configuration

| Setting | Value | Source |
| --- | --- | --- |
| Cards | GPU 2 alone, or both in a layer split at `MODEL_LAYER_SPLIT`, the first layer of the second card | |
| Context | 64k, one request at a time | llama.cpp's one 64k slot |
| Engine arguments | `--expert-cache auto --prefill auto --kv-streaming on`, the shipped expert profile | setup's config |
| HIP settings | 3 GiB VRAM and 16 GiB RAM left free, prompt sub-batch 1024, 4 GiB prompt budget | setup's values for a discrete card of 20 GB or more; no hipBLASLt table exists for gfx1030 |
| RAM tier | `STRATA_GLM_RAM_RESIDENT=1`: every expert outside VRAM pinned in RAM | this box's RAM holds them; nothing is read from the SSD while it answers |
| Prompt reuse | `STRATA_GLM_NO_REUSE=1`: no snapshot of the last prompt, no SSD slots, no checkpoints | every request reads its whole prompt, as the probes' cold rows need; with only slots and checkpoints off, a repeated prompt still read 1 of 24 tokens |
| Reasoning | `reasoning_effort: none` | llama.cpp runs `--reasoning-budget 0`; Maya's default is high |
| Sampling defaults | temperature 1.0, top-p 0.95 | Maya's, the model's generation_config |

On two cards, the engine's split search (`MODEL_LAYER_SPLIT=auto`) prices each card from HIP's
memory clock, which reads 64 GB/s on the V620 against the card's 512 GB/s. It then gives GPU 2
only the dense layers 0–1, with no expert pool and no prompt path, so every prompt runs token by
token. `MODEL_LAYER_SPLIT=24` gives each card 21 MoE layers. Two-card loads at layer 24 stalled
on long prompts ([test record](../glm53-flash/runs/2026-10-16-maya.md#stage-2-arms)).

## Differences from llama.cpp that matter to the tooling

- Responses carry llama.cpp's `timings` names (`prompt_n`, `cache_n`, `predicted_per_second`,
  `draft_n`, `draft_n_accepted`).
- Reasoning effort takes `none`, `low`, `high` or `max`, and a caller's effort wins over the
  config's.
- Maya's `strata-device` prints HIP's device 0 only.
