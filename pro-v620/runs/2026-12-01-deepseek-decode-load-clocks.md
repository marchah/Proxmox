# Host memory: DeepSeek decode under memory load or CPU load

Plan committed 2026-12-01 · Run 2026-12-01 · Status: done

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

From the run's `env.txt` (`/root/membench/memload-2026-12-01-1121/env.txt`):

```text
date: 2026-12-01T11:21:42-05:00
harness: 4a1e735c5bbcbadeebd61b1634eaa96193710766
kernel: 7.0.14-29-pve
bios: P4.30 05/20/2026
cpu: AMD EPYC 7532 32-Core Processor
governor: schedutil
numa_nodes: 1
thp: always [madvise] never
gcc: gcc (Debian 14.2.0-19) 14.2.0
order: off mem cpu mem cpu off cpu off mem off cpu mem; plan: prose,code; cool 58 C; cap 66 C
hogs: 16 threads on 0-7,32-39; mem 500000000 doubles (4 GB), 200 passes a run; lane CPUs 8-31
ct125: cores 48, cpuset 8-31,40-63, memory 474679, GPU 2 (renderD128, card1, kfd)
engine: strata-dsv41 0.1.59.1 build 6e724dd2f
guests: 125 running; 120, 121, 123, 126, 127, 200, 201 stopped
checksums:
  85a11a77dfe9a37d8f1f8dfd23b25084572de0c47f5e162d6549641d0a5e643e  /opt/strata-v620-dslast-r101/build-hip/strata-dsv41
  68e81fe1b05b1d969cc6f807b585704d8c82bc0296ff4b21a97ddcd8778bf2e0  /home/agent/strata-serve/deepseek41.json
  455d2940aeef36daa83272c312f3fb8d15b9e1e81fde17d4c6457462c0684a28  /models-dev/211-upstream-spike/prompts/maya-ab-v1.json
  451144a24b20fbd3ce4054cc69db9258d257611ae65ba86173da3e1645d0c843  /models-dev/211-upstream-spike/bin/maya_ab.py
  d0a78d9b8ba5018bac0e2c892bb3f3725c100308ea31189c65ef444580a955f3  bin/hog
  96df8e4671c37c0133a34dd597a1fb30e68c841f12f838f3f08580bc9393102e  bin/cpuspin
  1017b29d9a5fd6f22e3ee0ae45d9258bbcebf31c1e1802be5a1d6c90a9d47171  .../pro-v620/host-memory/membench-readbw.c
  d0d096e73ffcaa7ebeb7aaba441b4e8b41531c0768b89b25b0d0382dfe062694  .../pro-v620/host-memory/cpuspin.c
```

The CT 125, guest and path lines are condensed. The engine, its config, the prompts, the client and the memory hog
are byte for byte those of the first run.

---

## Results

Run 2026-12-01 11:21–11:38 ET. The engine was ready 84 s after its start. Every block started with the hottest DIMM
at or below 58 °C; the hottest reading was 62 °C, so no block was capped. The server's own counter shows 27 requests
since the start, the client's 26 and the readiness check, so no other client sent requests. As in the first run,
every request generated 512 tokens and no two blocks gave the same answer (12 different answers of 12 for each
request). Raw data and the full tables: `summary.md` in `/root/membench/memload-2026-12-01-1121/`.

Decode by the server's own count, t/s, median of four blocks with their range:

| Arm | Essay | Against no hog | Program | Against no hog | CPU lane share |
| --- | ---: | ---: | ---: | ---: | ---: |
| `off` | 21.81 (21.63–22.19) | — | 28.76 (28.16–29.25) | — | 54.4% / 54.3% |
| `mem` | 19.33 (18.96–19.60) | −11.4% | 24.10 (23.33–24.46) | −16.2% | 54.0% / 53.8% |
| `cpu` | 21.62 (21.45–21.82) | −0.9% | 28.32 (28.06–29.43) | −1.5% | 54.0% / 54.3% |

Every memory-hog block decoded both requests slower than every block of the other two arms; the compute-hog and
no-hog ranges overlap. The client's count gives the same picture: essay −11.3% and −0.9%, program −11.5% and +0.6%.

Package power and clocks, medians of the block means (each block mean over the 2 s samples inside it):

| Arm | Package | Lane CPUs busy | Lane clock while busy | Hog CPUs busy | Hog clock while busy | Hog's read rate |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `off` | 149.6 W | 86.9% | 3,244 MHz | 1.0% | — | — |
| `mem` | 162.9 W | 88.5% | 3,168 MHz (−2.3%) | 97.7% | 3,190 MHz | 49.6 GB/s |
| `cpu` | 162.1 W | 88.1% | 3,036 MHz (−6.4%) | 100% | 3,076 MHz | — |

With the engine stopped: idle 60.8 W; the memory hog alone 109.0 W at 64.7 GB/s; the compute hog alone 104.5 W.
Both hogs' CPUs ran at 3,296 MHz alone.

## Deviations

- **Server figures regenerated after the run.** In blocks 3 and 4 the server's second call for the program, after
  the thinking cap, reused 313 tokens (the first call's prompt and its thinking) instead of 57, and the harness's
  summary took those calls as new requests and left out every server figure. `summary.md` was regenerated from the
  same raw data by the harness at `0278277`, which groups such calls; the first summary is kept as
  `summary-4a1e735.md`.

## Conclusion

- **The slowdown is the memory traffic, not the clock.** The memory hog slowed decode by 11.4% (essay) and 16.2%
  (program), reproducing the first run's 9.0% and 15.6%; the compute hog, at the same package power, by 0.9% and
  1.5%. The plan's "memory" verdict holds: more than 10% slower with the memory hog, within 5% with the compute hog.
- **The clock clause was met too, and the compute arm answers it.** Under the memory hog the lane CPUs ran 2.3%
  slower while busy (criterion: more than 2%). The compute hog cut their clock by 6.4%, nearly three times as much,
  and decode moved by 0.9% and 1.5%. A 2.3% clock drop cannot account for an 11–16% decode drop.
- **The CPU lane responds to memory, not to its clock**, against what the engine's source says of it: about 49 GB/s
  of reads on other cores, a third of what the host can read, slowed decode by 11–16%, while 6.4% less clock did
  almost nothing.
- This shows that the engine work for NPS4 has something to win; it does not show that NPS4 would help. Whether to
  do it is the owner's decision.
