#!/usr/bin/env bash
# One cell of the agent-serving test's speed part, inside CT 200 (the bench runner).
# agent-serving-test.sh pushes it to /usr/local/bin/qwen4-speed-cell and runs it under
# ../../bench-runner/host/run-with-target-telemetry.sh:
#
#   qwen4-speed-cell <sessions> "<sweep points>" <run-id>=<base-url> [<run-id>=<base-url>...]
#
# For each server: the workloads suite with only the agent sessions (coding:<sessions>, one
# rep) into /results/<run-id>/, all servers at once; then, all at once again, the concurrency
# sweep into /results/<run-id>/sweep-concurrency/. Exits non-zero if any of them failed.
set -Eeuo pipefail

readonly MODEL="qwen4-35b-a3b"
sessions="${1:?usage: qwen4-speed-cell <sessions> <points> <run-id>=<base-url>...}"
points="${2:?sweep points}"
shift 2
(($# > 0)) || { echo "no <run-id>=<base-url> given" >&2; exit 2; }

set -a
# shellcheck disable=SC1091
source /etc/bench-runner.env
set +a

# suite and sweep are called through ${stage} below.
# shellcheck disable=SC2329
suite() {  # <run-id> <base-url>
  MODEL_API_URL="$2" MODEL_IDENTIFIER="${MODEL}" BENCHMARK_PROFILE=workloads BENCHMARK_RUN_ID="$1" \
    BENCHMARK_DESCRIPTION="qwen4 agent-serving speed: $1" RUN_LLAMA_BENCHY=false RUN_LM_EVAL=false \
    RUN_DOC_INGEST=false BENCHMARK_AGENT_PRESETS="coding:${sessions}" BENCHMARK_RUNS=1 \
    /usr/local/bin/llm-bench-suite
}
# shellcheck disable=SC2329
sweep() {  # <run-id> <base-url>
  # shellcheck disable=SC2086  # points is a list
  python3 "${BENCH_RUNNER_DIR}/scripts/benchmarks/run-sweep.py" --mode concurrency \
    --base-url "$2" --model "${MODEL}" --points ${points} --requests 16 \
    --output-dir "${BENCHMARK_OUT_ROOT:-/results}/$1/sweep-concurrency"
}

status=0
for stage in suite sweep; do
  pids=()
  for target in "$@"; do
    "${stage}" "${target%%=*}" "${target#*=}" &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do wait "${pid}" || status=1; done
done
exit "${status}"
