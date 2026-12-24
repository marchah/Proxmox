# Ansible: one-command benchmark batch

Drives the LLM-runtime benchmark batch on the Proxmox host from this machine.
`gpu` picks the V620 to benchmark through the llama.cpp container that serves it, and neither
card has one now. `gpu=1`, the default, stops with an error: its target, CT 120 (Qwen3.6-35B-A3B
on llama.cpp), was removed on 2026-12-07. `gpu=2` stops too: its llama.cpp target, CT 123,
was removed on 2026-12-03. CT 125 serves another model on both cards, from a unit this playbook does not drive. The
`gpus` map in `benchmark.yml` keeps GPU 1's entry, CT 120 as its provisioner builds it: model,
context, slot counts, reload helper and results folder. After a rebuild or a restore
([pro-v620/](../pro-v620/README.md#ct-120-provisioning)), remove `"1"` from `retired_gpus` to
benchmark it again. `model` runs a model that is not deployed in that container instead,
for a usage test: its entry in the `models` map overrides the GPU's. The map is empty;
`glm53f`, GLM-5.3-Flash in CT 123, stops with an error too. Once a GPU has a target, it:

1. pushes the local `bench-runner/` suite to the host (latest, incl. uncommitted),
2. provisions CT 200 if it is missing (idempotent), or starts it if it is stopped and
   shuts it down again at the end,
3. injects `HF_TOKEN` into the container's `/etc/bench-runner.env`,
4. checks the GPU container is serving its model and has its reload helper, then
   (re)loads the model at the chosen `--parallel`,
5. runs the batch: the regression items (baseline, concurrency sweep, input-length
   sweep, soak), then the agent-session and document-ingestion workloads at the server's
   operational slot layout (`bench-runner/BENCHMARKS.md`),
6. fetches the new result folders into `pro-v620/results/llamacpp/parallel-<n>/`.

The containers have no SSH of their own, so the playbook connects to the Proxmox
host over SSH and acts on the LXCs via `pct`. This is the "light" version — it
orchestrates the existing bash scripts rather than reimplementing them.

## Setup (once)

- Install Ansible on this machine: `pipx install ansible` (or `brew install ansible`).
- SSH-key access to the Proxmox host as `root`.
- Point Ansible at your host **without committing it** — the inventory reads the
  connection details from the environment. Either:
  - export the connection vars (these override everything):
    `export PVE_HOST=<proxmox-ip>` (and `PVE_USER=...` if not `root`); or
  - add a `Host pve` block to `~/.ssh/config` (with `HostName`/`User`/`IdentityFile`)
    and set nothing — the inventory falls back to the `pve` SSH alias.
- `cp secrets.yml.example secrets.yml` and put your real `hf_token` in it
  (`secrets.yml` is gitignored).

## Run

The repo-root `Makefile` wraps the common invocations (run from the repo root). `bench`,
`smoke` and `context-sweep` stop at the playbook's first task while neither GPU has a target;
the comments below describe a run on a rebuilt CT 120.

```bash
make help            # list targets
make ping            # test SSH connectivity to the Proxmox host
make check           # syntax-check the playbook
make smoke           # plumbing test (push + reload and restore, no benchmarks)
make bench           # full batch on GPU 1, --parallel 4 (benchmark default; CT 120 ships --parallel 2)
make bench GPU=2     # stops: GPU 2 has no llama.cpp target since CT 123's removal on 2026-12-03
make bench SUITE=short  # regression items only: no agent sessions or document ingestion
make bench INGEST=false # skip document ingestion (AGENT=false skips the agent sessions)
make bench PARALLEL=1 # single-slot run
make context-sweep   # context-length sweep on top of the batch (takes the same flags)
```

The raw equivalents (the repo-root `ansible.cfg` sets the default inventory, so `-i` is
optional):

```bash
ansible-playbook ansible/benchmark.yml -e @ansible/secrets.yml

# parallel=1 (single slot; results land in .../parallel-1/). Default is 4 on GPU 1.
ansible-playbook ansible/benchmark.yml -e @ansible/secrets.yml -e parallel=1
```

Useful extra vars: `gpu` (`1` or `2`; each stops with an error while it is in `retired_gpus`),
`model` (none defined),
`parallel` (benchmark concurrency, default 4 on GPU 1), `restore_parallel` (what the server
is reloaded to when the run finishes: 2 on CT 120, the operational `--parallel`; decoupled
from `parallel` so a benchmark never leaves prod downgraded; the workloads item also runs at
it), `agent_depth` (where agent sessions stop), `suite` (`full`, `short` or `workloads`),
`run_agent_sessions` and `run_doc_ingest` (drop one workload), `reload_model=false` (skip
the model reload), `runtime_label=<name>` (force a separate results folder), or override the `benchmarks`
list. An item is a command string, or `{cmd, parallel}` to reload the server at its own slot
count first. The workloads' results land in the same `parallel-<n>/` folder as the rest
of the batch; their summaries record the slot layout they ran on.

### Optional: context-length sweep

Host-orchestrated — reloads the model at each context length and benches it through
the host-telemetry sidecar. Results land in `pro-v620/results/llamacpp/context-sweep/`.

```bash
# add the sweep on top of the standard batch:
ansible-playbook -i ansible/inventory.ini ansible/benchmark.yml -e @ansible/secrets.yml \
  -e context_sweep=true -e context_sweep_contexts="4096 16384 32768 65536"

# or run ONLY the context sweep (skip the standard batch):
ansible-playbook -i ansible/inventory.ini ansible/benchmark.yml -e @ansible/secrets.yml \
  -e context_sweep=true -e '{"benchmarks": []}'
```

The sweep walks the model through small per-context reloads, so `run-context-sweep.sh`
restores the GPU container to the configured context/`--parallel` via an EXIT trap when it finishes —
even if it errors or is interrupted. A failed sweep no longer aborts the play (results are
still fetched); the failure is reported at the end.

## Notes

- It pushes your **local** checkout — commit/push to the branch when the results
  look good (not before each run).
- Results land in the gitignored `pro-v620/results/llamacpp/parallel-<n>/`; raw
  run data is not committed.
- Provisioning is skipped if CT 200 already exists; the model reload and the batch
  run every invocation. A run that fails partway leaves a CT 200 it started running.
- The batch also samples the BMC's DIMM temperatures on the host and flags the
  66 °C bandwidth cap in each run's `REPORT.md` and `SLO.md` (`bench-runner/BENCHMARKS.md`).
- The batch auto-retargets the GPU container's current IP before running, so a recreated or
  renumbered model container (e.g. a rebuilt CT 120, or a model swap that picks up a new
  DHCP lease) is benchmarked correctly without hand-editing `local-model.env`.
