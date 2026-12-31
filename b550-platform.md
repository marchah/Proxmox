# The earlier B550 platform

Until 2026-09-16 the lab ran on an MSI MAG B550 Tomahawk Max with a Ryzen 5 5600: first a
Radeon RX 6700 XT, then the two Radeon Pro V620s. None of its scripts apply to the ROMED8-2T.
This page keeps what they measured. The code is in git at `65b5e78`:
[rx-6700-xt/](https://github.com/marchah/Proxmox/tree/65b5e78/rx-6700-xt),
[fan-control/](https://github.com/marchah/Proxmox/tree/65b5e78/pro-v620/fan-control),
[gpu-ab-bench/](https://github.com/marchah/Proxmox/tree/65b5e78/pro-v620/gpu-ab-bench).

## Radeon RX 6700 XT

Qwen3.5-9B Q4_K_M on Vulkan (RADV), 64k context in four slots, thinking on, measured
2026-06-27 and 2026-06-28. Every prompt was distinct, so no request reused a cached prefix.

| | llama.cpp b9828 | LM Studio |
| --- | ---: | ---: |
| One stream, short prompts, t/s | 56 | 53 |
| Total t/s at 1 / 4 / 16 streams, 512 tokens in, 128 out | 42 / 80 / 80 | 33 / 42 / 47 |
| Cold prefill, time per 1k tokens | about 1.4 s | about 2 s |
| Longest cold prompt with valid output | 32k (longest tested, one slot) | about 6k |

- **LM Studio returned garbage on long cold prompts.** Runs of `?` came back in 0 of 4 loads
  at 6,656 tokens, 1 of 4 at 7,168, 2 of 4 at 7,680 and 4 of 4 at 8,192, with LM Studio's
  llama.cpp Vulkan runtime 2.22.0 and Mesa 25.2.8. Every later request then returned garbage
  too, until the model was reloaded. The same prompt served from the prefix cache was fine.
  Heat and memory were ruled out. llama.cpp b9828 did not reproduce it.
- **One slot serializes.** With `--parallel 1` the total stayed at 42 t/s from 1 to 16
  streams, while four slots cost a single stream nothing.
- **Repeated prompts flatter a server.** With one identical prompt, LM Studio's total read
  about 90 t/s against 47 with distinct ones.
- **Thinking does not change token speed.** Decode, prefill and soak were the same with it off.

## Fans on the B550

- The board's fan controller is a Nuvoton NCT6687D. Linux's in-tree `nct6683` driver exposes
  it read-only; the out-of-tree [`nct6687`](https://github.com/Fred78290/nct6687d) DKMS driver
  makes the PWM channels writable.
- Only the PUMP_FAN1 header sends a PWM signal. The SYS_FAN headers run in DC mode and cannot
  control a fan that has its own power supply.
- Prove control by driving the channel to 0 and checking that the fan stops. A healthy tach
  reading does not prove it.
- A 9733 blower draws 12 V at 1.5 A, more than a 1 A fan header supplies. Both hung off a
  SATA-powered PWM hub, which returns the tach of one blower only.
- The two blowers held the cards at 62 and 73 °C junction at 51% duty with both under load
  (2026-08-22). A shared 120 mm fan in a shroud reached 91–97 °C at full speed, and a pair of
  40 mm Arctic S4028-6K reached 106 °C and throttled.
- The printed blower mount is [Thingiverse 7296707](https://www.thingiverse.com/thing:7296707).

## Two V620s on the B550

One card sat on a CPU slot at PCIe Gen4 x16, the other on a chipset slot at Gen3 x4. The slot
test identified the cards by slot, not by `unique_id`, so it does not say which card was where.

- **The x4 slot cost a fixed 3.5–4 ms per decoded token** (llama.cpp b10361, 2026-08-22,
  `llama-bench`, three interleaved rounds). That is 22% of decode on Qwen3.6-35B-A3B, which
  takes 12 ms per token, and 7% on the dense Qwen3.8-27B, which takes 53 ms. Prefill did not
  suffer. `current_link_speed` misreports the link: read `pp_dpm_pcie` under load.
- **The second card is about 3% slower in the same slot.** On 2026-07-09 it replaced the first
  card in its slot and ran the same batch (Qwen3.6-35B-A3B, b9835): 120 t/s at four streams
  against 123–124, and 50 s to read a cold 32k prompt against 48. The ROMED8-2T
  [card comparison](pro-v620/runs/2026-10-08-card-ab.md) found the same gap.
- **q8_0 KV can empty an answer.** On Qwen3.8-27B with thinking on, the model never closed its
  reasoning and returned empty content, at full speed. With `reasoning_effort: none`, the output
  was byte-identical to f16 at twice the context, and 9% faster. Hash the output when comparing
  KV types: `e3b0c44298fc…` is the SHA-256 of an empty string.
- **Repetition inflates speculative decoding.** At a draft length of 6 the model collapsed into
  repeated text, which raised both speed and acceptance. Score each output's share of distinct
  8-grams.
- **Two identical cards need proof of placement.** Map `Vulkan0` and `Vulkan1` to a card with
  `vulkaninfo`'s `pciBus`, then check on the host that the expected card's
  `mem_info_vram_used` rose.
