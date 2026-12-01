# Host memory: DeepSeek decode under memory load

Plan committed 2026-12-01 · Run 2026-12-01 · Status: planned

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

Intended: kernel 7.0.14-29-pve, BIOS P4.30 with NPS1, CT 125's engine and config as served; replaced by the run's
`env.txt` when it starts.

---

## Results

## Deviations

## Conclusion
