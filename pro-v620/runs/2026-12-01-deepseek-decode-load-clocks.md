# Host memory: DeepSeek decode under memory load or CPU load

Plan committed 2026-12-01 · Run 2026-12-01 · Status: planned

## Question

On [2026-12-01](2026-12-01-deepseek-decode-memory-load.md), CT 125's DeepSeek decoded 9–16% slower while
`membench-readbw.c` read memory at about 49 GB/s on cores 0–7. That passes that plan's bar for "limited by memory",
but the hog also kept 16 threads busy and added package power, and core clocks were not recorded. The engine's CPU
lane is compute-bound, so a lower clock on CT 125's cores would slow decode without any memory effect. Was the
slowdown the memory traffic or the clock?

## What answers it

Two measures, each arm against the hog-off blocks, leaving out capped blocks:

- the server's own decode rate for the essay and the program, median over each arm's blocks;
- the clock of CT 125's lane CPUs while busy (APERF/MPERF against the 2.4 GHz base, CPUs 8–31, where the engine pins
  its workers), median of the block means.

Verdicts:

- **Memory:** the memory hog decodes more than 10% slower on either request, and the compute hog within 5% of no hog
  on both. Busy cores and package power alone do not slow decode; memory traffic does.
- **Clock:** the compute hog decodes more than 5% slower on either request, or the lane CPUs' clock while busy is more
  than 2% lower under the memory hog than without it. The record then gives the decode change beside the clock change.
- Anything else: inconclusive.

## Configurations

CT 125 as served, as in the first run: `strata-deepseek.service`, one V620, DSpark on, cores 8–31 and their siblings;
BIOS NPS1, APBDIS Auto, DF C-states enabled. Three arms, each run on CPUs 0–7 and 32–39 (cores 0–7 and their
siblings, none of CT 125's) with 16 threads:

| Arm | The host meanwhile |
| --- | --- |
| `off` | nothing else running |
| `mem` | [`membench-readbw.c`](../host-memory/membench-readbw.c) with a 4 GB array and 200 passes a run, back to back, as in the first run |
| `cpu` | [`cpuspin.c`](../host-memory/cpuspin.c): AVX2 FMAs on registers, no memory traffic |

A check while planning, with the engine idle: `cpuspin.c` alone raised the package from 76 W to 106 W, its CPUs
100% busy at about 3.29 GHz. The EPYC 7532's TDP is 200 W.

Each block sends `maya_ab.py`'s `prose` and `code` requests (512 tokens each, temperature 0, seed 1) from
`prompts/maya-ab-v1.json`, as in the first run. A warm-up block first, not counted; then twelve blocks:
off, mem, cpu, mem, cpu, off, cpu, off, mem, off, cpu, mem. Each arm runs four times and in each third of the run.

Left out:

- NPS4 and other BIOS settings, other model configurations and concurrent streams, as in the first run.
- A second level of memory load: the question is the first run's cause, at its load.

## Controls

- Every 2 s, `clocks.tsv` records the package's power (RAPL) and, for the lane's CPUs and the hog's, the share of
  time busy and the clock while busy.
- With the engine stopped, calibration windows measure the host idle (10 s), the memory hog alone (30 s) and the
  compute hog alone (15 s).
- As in the first run: one engine start after a warm-up block, the DIMM gate at 58 °C and the cap at 66 °C, and the
  engine's per-request lines matched with the client's requests to show any other client.

## Method

- Harness: this commit, staged with `../push-harness.sh`, run as
  `ORDER="off mem cpu mem cpu off cpu off mem off cpu mem" /root/harness/<sha12>/pro-v620/host-memory/decode-under-load.sh`,
  otherwise with its defaults (`PLAN=prose,code HOG_CPUS=0-7,32-39 HOG_THREADS=16 LANE_CPUS=8-31 COOL_C=58 CAP_C=66`).
- Expected duration: 20–30 minutes.
- Raw data: `/root/membench/memload-<date-time>/` on the host, as in the first run, plus `clocks.tsv` and
  `calib.tsv`.

## Safety

- CT 120 (`llamacpp`) and CT 121 (`hermes`) have been shut down since the first run; CT 123, 126, 127, 200 and 201
  are stopped. They stay down until the owner says to start them.
- CT 125 stays up; its service restarts once and serves again at the end.
- Both hogs run only on CPUs 0–7 and 32–39. The GPU thermal watchdog maps GPU 2 to `125:@container`. No reboot and
  no BIOS change.

## Environment

Intended: as in the first run (kernel 7.0.14-29-pve, BIOS P4.30 with NPS1, `strata-dsv41` build `6e724dd2f`);
replaced by the run's `env.txt` when it starts.

---

## Results

## Deviations

## Conclusion
