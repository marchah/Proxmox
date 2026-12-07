# Benchmark Runner LXC

This folder creates a small disposable LXC for running the local AI benchmark
suite.

The goal is repeatable results across Proxmox changes while keeping benchmark
tooling out of the model containers. The suite targets an
OpenAI-compatible `/v1` endpoint, so it benchmarks either runtime engine
(LM Studio or llama.cpp) without changes.

## What Gets Installed

The script creates an unprivileged Debian LXC and installs the benchmark suite
under:

```text
/opt/bench-runner
```

It includes:

- `scripts/benchmarks/run-ai-benchmark-suite.sh`
- `scripts/benchmarks/benchmark-openai-api.py`
- `scripts/benchmarks/benchmark-agent-session.py` and `benchmark-doc-ingest.py`
- `scripts/benchmarks/bench_common.py`: the real-text corpus and llama-server helpers
- `scripts/benchmarks/system-sampler.py`
- `scripts/benchmarks/evaluate-slos.py`
- `scripts/benchmarks/write-benchmark-report.py`
- benchmark profiles, promptsets, and SLO config under `config/`
- optional `llama-benchy`
- optional `lm_eval`

The LXC writes results to `/results`.

## Create The Runner

Run on the Proxmox host as `root`:

```bash
./create-lxc-bench-runner.sh
```

Or run directly from GitHub without cloning:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/marchah/Proxmox/main/bench-runner/create-lxc-bench-runner.sh)"
```

Useful overrides:

```bash
VMID=200 LXC_HOSTNAME=bench-runner ./create-lxc-bench-runner.sh
TARGET_LXC_VMID=<ct> ./create-lxc-bench-runner.sh
TARGET_BASE_URL=http://192.168.50.123:1234/v1 ./create-lxc-bench-runner.sh
OPENAI_MODEL=served-model-id ./create-lxc-bench-runner.sh
INSTALL_LM_EVAL=0 ./create-lxc-bench-runner.sh
```

With `TARGET_LXC_VMID` set, the script discovers that container's IP; without it or
`TARGET_BASE_URL`, it uses the placeholder `http://llm-runtime:1234/v1`. It writes the target
OpenAI-compatible API URL to:

```text
/opt/bench-runner/config/local-model.env
```

It also queries `<target-url>/models` and uses the first served model id. Use
`OPENAI_MODEL` only if you need to force a specific model id.

## Benchmark Commands

Run these from the Proxmox host. Wrap each in `bash -lc '…'` so `/usr/local/bin`
(where the wrappers live) is on PATH — bare `pct exec` uses a minimal PATH that
omits it:

```bash
pct exec 200 -- bash -lc 'llm-bench-baseline'
pct exec 200 -- bash -lc 'llm-bench-concurrency'
pct exec 200 -- bash -lc 'llm-bench-soak'
pct exec 200 -- bash -lc 'llm-bench-quality'
pct exec 200 -- bash -lc 'llm-bench-workloads'
```

The wrappers call the benchmark suite with these profiles:

- `baseline`
- `concurrency`
- `soak`
- `quality`
- `workloads`

The runner only targets the LLM runtime's OpenAI-compatible endpoint (LM Studio
or llama.cpp). Each profile runs `openai-direct` and `llama-benchy` by default;
the `quality` profile also runs `lm-eval`. The `workloads` profile runs only the
agent sessions and document ingestion, long-context workloads shaped like the traffic
CT 120 served (see `BENCHMARKS.md`); its `coding` preset needs 128k slots.

For advanced overrides:

```bash
pct exec 200 -- bash -lc 'BENCHMARK_REQUESTS=5 BENCHMARK_CONCURRENCY=2 llm-bench-baseline'
pct exec 200 -- bash -lc 'RUN_LLAMA_BENCHY=false llm-bench-suite'
pct exec 200 -- bash -lc 'BENCHMARK_PROFILE=baseline BENCHMARK_RUN_ID=manual-test llm-bench-suite'
```

## Bottleneck Sweeps

Find where the hardware stops scaling (not which model is best):

```bash
pct exec 200 -- bash -lc 'llm-bench-sweep concurrency --points 1 2 4 8 16'
pct exec 200 -- bash -lc 'llm-bench-sweep input-length --points 128 512 2048 8192'
```

Each writes `curve.md`/`curve.json`; the concurrency sweep flags the saturation knee.

## Hardware-Bottleneck Tools (Proxmox host)

The suite already records GPU util/VRAM/clocks/temps from inside the LXC (see
Metrics Scope below), so the context sweep is the main host-side tool — it reloads
the model at each context length, which the in-LXC suite can't do. It reloads through
the container's helper (restart, waits for `/health`). `GPU_VMID` is required; the model,
helper and restore defaults are CT 120's, as its provisioner builds it (`llamacpp-reload`).

```bash
# Sweep context length and correlate VRAM with TTFT/latency/throughput
GPU_VMID=<ct> CONTEXTS="4096 16384 32768 65536" ./host/run-context-sweep.sh
# Another model: also set MODEL_KEY, RELOAD_HELPER and the RESTORE_* values (BENCHMARKS.md)
# Optional (redundant with the suite's own telemetry): sample a container's GPU
# around any command — handy for non-benchmark commands
GPU_VMID=<ct> ./host/run-with-host-telemetry.sh pct exec 200 -- bash -lc 'llm-bench-baseline'
```

See `BENCHMARKS.md` for details.

## Metrics Scope

This runner records request latency, TTFT, throughput, and prefill (pp) and decode (tg)
rates kept apart (from llama-server `timings`; see `BENCHMARKS.md`) **and**
GPU telemetry — utilization, VRAM, core clocks, and temperatures — because
`system-sampler.py` reads the Proxmox host's `/sys/class/drm` and hwmon even from
this unprivileged LXC. A baseline run captured 99% GPU util, 7.24 GiB VRAM, and a
103 °C junction temperature.

Caveat: the amdgpu counters are only meaningful **under load**. Some engines (e.g.
LM Studio) free VRAM when idle, so `mem_info_vram_used` can read near-zero between
requests — don't read it at idle and conclude the model is on CPU (judge that by
throughput). A resident `llama-server` (as on the V620) keeps VRAM allocated, so
its idle reading stays high;
`gpu_busy_percent` can also return `EBUSY`. Trust the per-run telemetry peaks.

Before each run, the suite preflights the endpoint and aborts with a clear error
if `MODEL_API_URL` is unreachable or `MODEL_IDENTIFIER` is not served. Set
`BENCHMARK_PREFLIGHT=false` to skip (e.g. a server with no `/v1/models` route).

## Results

Each run writes a benchmark run folder under `/results`:

```text
/results/<run-id>/
  REPORT.md
  SLO.md
  manifest.json
  versions.json
  openai-direct/
  llama-benchy/
  agent-sessions/      (workloads profile)
  doc-ingest/          (workloads profile)
  slo-report.json
```

Download the results archive to the Proxmox host:

```bash
pct exec 200 -- tar -C /results -czf /tmp/bench-results.tgz .
pct pull 200 /tmp/bench-results.tgz ./bench-results.tgz
```

Compare two runs:

```bash
pct exec 200 -- bash -lc 'llm-bench-compare /results/<baseline-run> /results/<candidate-run>'
```

Inspect the configured environment:

```bash
pct exec 200 -- bash -lc 'llm-bench-env'
```

## Cleanup

Destroy the benchmark runner when finished:

```bash
pct stop 200
pct destroy 200 --purge
```
