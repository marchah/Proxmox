# Host memory: DeepSeek decode under memory load

Plan committed 2026-12-01 · Run 2026-12-01 · Status: done

## Question

NPS4 raises the host's NUMA-local read bandwidth by 18–24%
([2026-11-19](2026-11-19-memory-bios-settings.md)). CT 125's DeepSeek engine (`strata-dsv41`, strata-v620 at
`9b7a1d84f` with its patches) copies the experts its CPU lane computes into RAM, 277.7 GB, and reads them there
every token with 24 threads. As built, it cannot use NPS4: it splits experts into at most two parts and binds part
`X` to Linux node `X`, while CT 125's cores sit on nodes 1–3 under NPS4. Teaching it to is two to three days of
engine work. That work can pay off only if the CPU lane's speed depends on memory. strata-v620's decode profile
(`prof-05`, 2026-10-28) has the GPU waiting for the lane 23 ms of a 59 ms token while the lane reads about 19 GB/s,
a seventh of what the host can read, and the engine's source calls those reads compute-bound.

Does CT 125's decode slow down while another process reads memory at full rate?

## What answers it

The server's own decode rate for each request (its log line: `N generated in M ms`), median over the hog-on blocks
against the median over the hog-off blocks, for the essay and the program separately, leaving out capped blocks.

- **Not limited by memory:** both medians with the hog within 5% of those without it. Loading memory near its
  limit does not slow the lane, so moving its memory closer cannot speed it up.
- **Limited by memory:** either median more than 10% lower with the hog. This does not show that NPS4 would help,
  only that the engine work has something to win.
- Between 5% and 10%: inconclusive.

Read beside it: the client's decode rate, the share of experts the CPU lane computed for each request (it should not
change with the hog), whether every block produced the same answers (greedy requests, so the same tokens and the same
expert picks), and the hog's own read rate alone and during the blocks.

## Configurations

CT 125 as it serves: `strata-deepseek.service` with `/home/agent/strata-serve/deepseek41.json`, one V620
(`0000:83:00.0`), DSpark on, cores 8–31 and their siblings. BIOS as on 2026-11-19 after the run: NPS1, APBDIS Auto,
DF C-states enabled.

| Arm | The host meanwhile |
| --- | --- |
| Hog off | nothing else running |
| Hog on | [`membench-readbw.c`](../host-memory/membench-readbw.c) built with a 4 GB array and 200 passes a run, run back to back with 16 threads on CPUs 0–7 and 32–39 (cores 0–7 and their siblings, none of CT 125's) |

Each block sends [`maya_ab.py`](https://github.com/marchah/strata-v620/blob/main/tools/v620/maya_ab.py)'s `prose`
and `code` requests: 512 tokens of an essay and of a program, temperature 0, seed 1, thinking at the server's
default, from `prompts/maya-ab-v1.json` (sha256 `455d2940`). A warm-up block comes first and is not counted; then
eight blocks in the order off, on, on, off, off, on, on, off.

On 2026-11-18, 8 threads of the same read pass took 113.0 GB/s of the host's 141.7, so the hog loads memory close to
its limit while the lane runs.

Left out:

- NPS4 and other BIOS settings: this run decides whether the engine work for NPS4 is worth doing.
- The standard model configurations (two GPUs, CPU only, an optimized split) and concurrent streams: the question is
  how the served configuration's CPU lane responds to memory load.
- Speculative decoding off: DSpark is part of the served configuration and stays on in both arms.
- Prompt reading: `prof-05` measured the CPU lane taking no part in it.

## Controls

- The same requests in every block, greedy; the answers are compared across blocks.
- Hog-off and hog-on blocks alternate in ABBA order on one engine start, after a warm-up block.
- The hog's rate alone, measured for 30 s with the engine stopped.
- Every block starts with the hottest DIMM at or below 58 °C; a block during which any DIMM reaches 66 °C, the
  [bandwidth cap](../host-memory/README.md#dimm-thermal-throttle), is left out of the medians.
- Each block's server log lines are matched one to one with the client's requests, so a request from another client
  during a block shows.

## Method

- Harness: this commit, staged with `../push-harness.sh`, run as
  `/root/harness/<sha12>/pro-v620/host-memory/decode-under-load.sh` with its defaults
  (`ORDER="off on on off off on on off" PLAN=prose,code HOG_CPUS=0-7,32-39 HOG_THREADS=16 COOL_C=58 CAP_C=66`).
- The script stops `strata-deepseek` for the hog's calibration, starts it and waits until it answers, runs the
  warm-up and the eight blocks, then leaves the service running.
- Expected duration: 30–45 minutes, most of it the engine's start (2–8 minutes) and the guests' shutdown and restart.
- Raw data: `/root/membench/memload-<date-time>/` on the host (`env.txt`, `blocks.tsv`, `hog.tsv`, `sensors.tsv`,
  `journal.txt`, the client's results under `client/`, `summary.md`), and the client's run directory in CT 125
  under `/models-dev/211-upstream-spike/runs/`.

## Safety

- Shut down before the run: CT 121 (`hermes`), then CT 120 (`llamacpp`) once `/slots` shows no request in progress.
  CT 123, 126, 127, 200 and 201 are already stopped. `pct shutdown` leaves `onboot` unchanged.
- CT 125 stays up; its service restarts once and serves again at the end. CT 120 and CT 121 stay down until the
  owner says to start them.
- The hog runs only on CPUs 0–7 and 32–39, which no running guest uses. The GPU thermal watchdog maps GPU 2 to
  `125:@container`. No reboot and no BIOS change.

## Environment

From the run's `env.txt` (`/root/membench/memload-2026-12-01-1044/env.txt`):

```text
date: 2026-12-01T10:44:36-05:00
harness: 499d56ea6d76e8538a531a55dc721dc170c18768
kernel: 7.0.14-29-pve
bios: P4.30 05/20/2026
cpu: AMD EPYC 7532 32-Core Processor
governor: schedutil
numa_nodes: 1
thp: always [madvise] never
gcc: gcc (Debian 14.2.0-19) 14.2.0
order: off on on off off on on off; plan: prose,code; cool 58 C; cap 66 C
hog: 16 threads on 0-7,32-39, 500000000 doubles (4 GB), 200 passes a run
ct125:
  cores: 48
  dev0: /dev/kfd,gid=993,mode=0660
  dev1: /dev/dri/renderD128,gid=993,mode=0660
  dev2: /dev/dri/card1,gid=44,mode=0660
  memory: 474679
  lxc.cgroup2.cpuset.cpus: 8-31,40-63
engine: strata-dsv41 0.1.59.1 build 6e724dd2f
guests: 125 running; 120, 121, 123, 126, 127, 200, 201 stopped
checksums:
  85a11a77dfe9a37d8f1f8dfd23b25084572de0c47f5e162d6549641d0a5e643e  /opt/strata-v620-dslast-r101/build-hip/strata-dsv41
  68e81fe1b05b1d969cc6f807b585704d8c82bc0296ff4b21a97ddcd8778bf2e0  /home/agent/strata-serve/deepseek41.json
  455d2940aeef36daa83272c312f3fb8d15b9e1e81fde17d4c6457462c0684a28  /models-dev/211-upstream-spike/prompts/maya-ab-v1.json
  451144a24b20fbd3ce4054cc69db9258d257611ae65ba86173da3e1645d0c843  /models-dev/211-upstream-spike/bin/maya_ab.py
  d0a78d9b8ba5018bac0e2c892bb3f3725c100308ea31189c65ef444580a955f3  bin/hog
  1017b29d9a5fd6f22e3ee0ae45d9258bbcebf31c1e1802be5a1d6c90a9d47171  /root/harness/499d56ea6d76/pro-v620/host-memory/membench-readbw.c
```

The guest list is condensed from eight lines.

---

## Results

Run 2026-12-01 10:44–10:57 ET. The engine was ready 73 s after its start and copied the CPU lane's 14,772 experts
(277.7 GB) into RAM in 39.5 s. Every block started with the hottest DIMM at or below 58 °C; the hottest reading was
61 °C, so no block was capped. The engine's log holds one request for each of the client's 18 (the warm-up's
included), so no other client sent requests. Raw data and the full table: `summary.md` in
`/root/membench/memload-2026-12-01-1044/`.

Decode by the server's own count (generated tokens over generation time), t/s, each request 512 tokens:

| Block | Hog | Essay | Program | CPU lane share of the experts | Hog's read rate | Hottest DIMM |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | off | 20.80 | 27.79 | 57.1%, 55.5% | — | 56 °C |
| 2 | on | 19.69 | 24.73 | 54.0%, 54.1% | 49.4 GB/s | 59 °C |
| 3 | on | 19.32 | 23.65 | 53.4%, 53.5% | 49.1 GB/s | 60 °C |
| 4 | off | 21.85 | 28.36 | 52.9%, 52.7% | — | 58 °C |
| 5 | off | 20.94 | 28.54 | 52.2%, 52.1% | — | 58 °C |
| 6 | on | 19.58 | 24.38 | 51.9%, 51.8% | 49.3 GB/s | 61 °C |
| 7 | on | 19.14 | 23.65 | 51.6%, 51.6% | 50.1 GB/s | 61 °C |
| 8 | off | 21.79 | 28.58 | 51.5%, 51.5% | — | 58 °C |

| | Hog off | Hog on | On against off |
| --- | ---: | ---: | ---: |
| Essay, server count (median; range) | 21.36 (20.80–21.85) | 19.45 (19.14–19.69) | −9.0% |
| Program, server count | 28.45 (27.79–28.58) | 24.02 (23.65–24.73) | −15.6% |
| Essay, client count | 21.32 | 19.41 | −9.0% |
| Program, client count | 22.14 | 19.38 | −12.5% |
| CPU lane share of the experts | 52.5% / 52.4% | 52.6% / 52.7% | — |

- Every hog-on block decoded both requests slower than every hog-off block.
- The client's count for the program includes the 5–6 s pause after the server closes the thinking at its cap; the
  server's count does not.
- The hog read 64.7 GB/s alone (two runs, engine stopped) and 49.1–50.1 GB/s during the hog-on blocks.

## Deviations

- **Server figures from the engine's log.** The engine writes its per-request lines to
  `/home/agent/strata-serve/engine.log`, not the service journal, so the run's own summary had no server figures.
  The part of that log from this start (from the line logging its expert copy) was copied into the run directory
  after the run as `engine.log`, and `summary.md` was regenerated by the harness at `098ee72`, which reads it and
  groups a request's two engine calls (the second one, after the thinking cap, reuses the first one's prompt). The
  first summary is kept as `summary-499d56e.md`.
- **The hog loaded memory less than the plan expected.** It read 64.7 GB/s alone, not about 113: on 2026-11-18 the
  8-thread figure spread its threads over all 32 cores, while this hog sat on cores 0–7, likely limited by the
  links of the two CCDs those cores belong to. During the blocks it read about 49 GB/s, a third of the host's
  141.7 GB/s.
- **The greedy answers were not the same from block to block** (8 different answers of 8 for each request), so the
  blocks did not run the same tokens. Every request generated 512 tokens, and the CPU lane's share of the experts
  was the same in both arms.
- **Not controlled: the CPU's clock.** The hog keeps 16 threads busy on cores 0–7, which adds package power, and the
  run did not record core clocks. A lower clock on CT 125's cores would slow the compute-bound CPU lane without any
  memory effect.

## Conclusion

- **By the plan's criterion, decode is limited by memory:** the program decoded 15.6% slower with the hog by the
  server's count (criterion: either request more than 10% slower), and the essay 9.0% slower. The hog read about
  49 GB/s, a third of what the host can read, and the CPU lane computed the same share of the experts in both arms.
- **The result does not isolate memory.** The hog also adds CPU load and package power, and core clocks were not
  recorded, so a lower clock on CT 125's cores during the hog-on blocks is not ruled out as the cause.
- As the plan says, a slowdown here does not show that NPS4 would help, only that the engine work could have
  something to win; whether to do it is the owner's decision.
