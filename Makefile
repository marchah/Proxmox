# Benchmark orchestration shortcuts around the Ansible playbook.
# Run from the repo root, e.g. `make bench` or `make bench SUITE=short`.
# (ansible.cfg here sets the default inventory, so no -i is needed.)

PLAYBOOK := ansible/benchmark.yml
SECRETS  := ansible/secrets.yml
# GPU=1 benchmarks CT 120 (0000:03:00.0). GPU=2 stops in the playbook: its llama.cpp target,
# CT 123, was removed on 2026-12-03. PARALLEL defaults per GPU in ansible/benchmark.yml.
GPU      ?= 1
# MODEL runs a model that is not deployed in the GPU's container (the `models` map in
# ansible/benchmark.yml); none is defined since MODEL=glm53f went with CT 123.
MODEL    ?=
PARALLEL ?=
RUNTIME  ?= llamacpp
# SUITE=full adds the agent-session and document-ingestion workloads to the batch;
# SUITE=short is the regression items only, SUITE=workloads the workloads only.
# AGENT=false or INGEST=false drops one workload.
SUITE    ?= full
AGENT    ?= true
INGEST   ?= true
# The batch stops on uncommitted benchmark code; ALLOW_DIRTY=true runs it anyway, for a
# scratch run no test record will cite (pro-v620/TEST-RECORDS.md).
ALLOW_DIRTY ?= false
SELECT   := -e suite=$(SUITE) -e run_agent_sessions=$(AGENT) -e run_doc_ingest=$(INGEST)
TARGET   := -e gpu=$(GPU) $(if $(MODEL),-e model=$(MODEL)) $(if $(PARALLEL),-e parallel=$(PARALLEL)) -e runtime=$(RUNTIME) -e allow_dirty=$(ALLOW_DIRTY)

.DEFAULT_GOAL := help
.PHONY: help ping check smoke bench context-sweep

help: ## List available targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) \
		| awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-14s\033[0m %s\n",$$1,$$2}'

ping: ## Test SSH connectivity to the Proxmox host
	ansible proxmox -m ping

check: ## Syntax-check the playbook
	ansible-playbook $(PLAYBOOK) --syntax-check

smoke: ## Plumbing test: push suite + reload model, run NO benchmarks (GPU, PARALLEL overridable)
	ansible-playbook $(PLAYBOOK) $(TARGET) -e '{"benchmarks": []}'

bench: ## Run the batch (GPU=1, MODEL, SUITE=full|short|workloads, AGENT/INGEST=false, PARALLEL, ALLOW_DIRTY)
	ansible-playbook $(PLAYBOOK) -e @$(SECRETS) $(TARGET) $(SELECT)

context-sweep: ## Run the context-length sweep on top of the batch (same flags as bench)
	ansible-playbook $(PLAYBOOK) -e @$(SECRETS) $(TARGET) $(SELECT) -e context_sweep=true
