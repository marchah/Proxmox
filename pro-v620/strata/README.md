# Strata for Qwen3.8-Flash-Next on CT 123

> **Retired 2026-12-03** with CT 123, and its Flash-Next data deleted. This page keeps the
> settings and what was learned; the installer, launcher and sweep tools are in git at
> [`65b5e78`](https://github.com/marchah/Proxmox/tree/65b5e78/pro-v620/strata).

[Strata](https://github.com/Niko1221/Strata) (MIT) is an inference engine built for one model
family, Qwen3.8-Flash-Next. It keeps every routed expert in a page-locked RAM arena and fills
the VRAM left after the dense weights with an expert cache. The cache adapts to the requests,
and the CPU computes the cache misses while the GPU works. The model's own MTP layer drafts
tokens. On AMD it runs through HIP (ROCm), not Vulkan.

It ran in CT 123 in place of the llama.cpp server
([qwen38-flash-next](../qwen38-flash-next/README.md)), on the same card (`0000:83:00.0`), port,
model name and GGUF files. Measurements are in the test records under
[`qwen38-flash-next/runs/`](../qwen38-flash-next/README.md#test-records).

## What is installed

Strata v0.1.44.1, built for gfx1030 on ROCm 10.0 from AMD's apt repository
(`/opt/rocm/core-10.0`), with llama.cpp's ggml at Strata's pin. The kernel driver was the host's
in-tree amdgpu (kernel 7.0.14-pve). ROCm's libraries stayed out of `ld.so`'s path, so
llama.cpp's Vulkan stack in the same container was unchanged.

HIP in an LXC that holds one of the two cards needs two container settings:
- `/dev/kfd` through Proxmox device passthrough (`dev0:`). It joins a running container.
- A DRM cgroup rule that allows only that card's two nodes (`c 226:1` card1 and `c 226:128`
  renderD128 for GPU 2) instead of `c 226:*`. KFD reports to a process every GPU whose render
  node the process's device cgroup allows. With `226:*` that includes GPU 1, which has no render
  node in the container. ROCm 10's thunk then fails to set GPU 1's memory policy (`Failed to set
  mem policy for GPU [0x1f6a]`), and HIP finds no device at all. With the narrow rule, GPU 1's
  KFD node reads `Operation not permitted` and HIP lists the one V620. llama.cpp serves
  unchanged under the same rule. [`ds41-host.sh`](../ds41/README.md#the-cards-ds41-hostsh)
  does this for CT 127.

## Model files

No other quantization was needed. The four UD-Q4_K_XL shards llama.cpp served had the
SHA-256s of the revision Strata supports (`38bb39e`; head `766911a` is byte-identical).
Strata loads their experts from the shards into its arena at start, with no repacked copy. Strata cannot use Unsloth's separate MTP GGUF heads. It
builds its own draft layer from the 31 `mtp.*` tensors of the BF16 checkpoint
`Qwen/Qwen3.8-Flash-Next` (HTTP range reads, about 5 GB), with Q2_0 experts, as its setup
does.

Other files Strata supports, for reference (its own measurements, on an R9700 32 GB):
- GSQ-RCO IQ3_S, Strata's native format, decodes faster (75/95 against 63/87 t/s for UD-Q4_K_XL
  on story/code) and agrees less with Q8_0: 87.7% against 93.1% of top tokens on Strata's
  yardstick.
- UD-Q5_K_XL is closer to Q8_0 (94.6%), at 57–60/81–83 t/s. Its experts fit this box's RAM.

## Configuration

The starting values. The engine reads the `STRATA_*` switches from its environment:

| Setting | Value | Source |
| --- | --- | --- |
| Experts | every expert in the RAM arena (no `--resident-budget-gib`) | setup.py's rule for Unsloth files when the experts and 16 GiB more fit the RAM |
| Expert cache | `--expert-cache auto`, `--vram-reserve-mib 1024`, the shipped `data/expert-profile.bin` | setup.py; docs/AMD_HIP.md's HIP starting arguments |
| Context, KV | 64k, `--kv int8`, `--kv-resident 32768` | llama.cpp's one 64k slot; setup.py streams KV from 64k |
| Prompt chunks | `--prefill auto` (8,192 tokens) | setup.py |
| Draft | MTP draft layer, `--spec 4 --spec-min-p 0.5` | setup.py |
| Cards | GPU 2 alone | on two cards the engine runs a layer split, or uses the second card as an expert helper |
| CPU expert workers | `--pool-workers 15` | CT 123's 24 CPUs sit on 21 cores; STREAM peaks at 16 threads ([memory bandwidth](../host-memory/README.md#bandwidth)) |
| n-gram (PLE) table | `--ple-io direct` from the NVMe store | engine default |
| Memory limit | `--memory-limit-mib 118784` | the engine cannot see CT 123's 120 GiB limit from inside |
| Reasoning | `reasoning_effort: none` | llama.cpp runs `--reasoning off` |
| Sampling defaults | temperature 1.0, top_k 20, top_p 0.95, min_p 0.05 | llama-server's `/props` on CT 123; Strata's own default is greedy |
| RDNA2 switches | `STRATA_HIP_PROMPT_F16=1`, `STRATA_SH_STREAM=1`, `STRATA_HIP_ADAPT_KERNEL_COPY=1` | docs/AMD_HIP.md: FP16 prompt GEMMs, the shared-expert stream, kernel copies for the #884 hang |
| Route tail skip | `STRATA_ROUTE_TAIL_SKIP=0` | it skips a missed expert every token of a verify window routes at rank 7 or lower. Off by default on gfx1030 (on for CUDA and RDNA4); pinned off, as setup.py does for Unsloth files with every expert in RAM, where it raised KL against Q8_0 from 0.056 to 0.086 (docs/QUANTS.md) |

## Differences from llama.cpp that matter to the tooling here

- No `/completion`, `/tokenize` or `/detokenize`. The probes run in chat mode
  (`PROBE_CHAT=true`).
- `cache_prompt` is ignored: the conversation cache reuses any matching prefix. A request
  with `"strata_checkpoint": false` reads its whole prompt (the probes send it on cold rows);
  check `timings.cache_n` in the response.
- Responses carry llama.cpp's `timings` names (`prompt_n`, `cache_n`, `prompt_per_second`,
  `predicted_per_second`, `draft_n`, `draft_n_accepted`). `/props`, `/slots` and
  `/metrics/prometheus` use llama-server's names.
- Reasoning effort takes `none`, `low`, `medium` or `high` (`xhigh` is accepted too). A
  caller's effort wins over the config's `none`: llama.cpp's `--reasoning off` ignores it, Strata
  thinks.
- `/v1/models` is empty until the engine has said READY; `/health` answers before.
- The server checks the `Host` header, so each host name that clients use must be allowed.

## Known gfx1030 issues upstream

- [#2457](https://github.com/Niko1221/Strata/issues/2457), open: on 0.1.44, IQ3_S output on
  RX 6000 cards turns to garbage while Q2_0 is fine; 0.1.43.1 is correct. UD-Q4_K_XL on
  gfx1030 is not reported either way. 0.1.43.1 does not run UD-Q4_K_XL's prompt path on AMD,
  so CT 123 ran 0.1.44.1, with output quality checked before speed.
- [#884](https://github.com/Niko1221/Strata/issues/884): verify hangs after long prompts
  when MMQ prompts, adaptive swaps and SDMA copies meet; `STRATA_HIP_ADAPT_KERNEL_COPY=1`
  avoids it at no measured cost.
- [#1103](https://github.com/Niko1221/Strata/issues/1103): AMD's 7.14 gfx103X wheels time
  out in verify. CT 123 used the ROCm 10.0 packages instead, the runtime of the
  community RX 6900 XT reports.
- hipBLASLt ships no gfx1030 kernels, so dense prompt GEMMs use rocBLAS; there is no
  tuning table.
