SHELL := /bin/bash
DEVCONTAINER_DIR := .devcontainer
SHELL_SCRIPTS := $(wildcard $(DEVCONTAINER_DIR)/*.sh)
PYTHON_SCRIPTS := $(wildcard $(DEVCONTAINER_DIR)/*.py) $(wildcard $(DEVCONTAINER_DIR)/vpnslots/*.py)
SLOT_PY := PYTHONPATH=$(DEVCONTAINER_DIR) python3 -m vpnslots

.DEFAULT_GOAL := help
.PHONY: help lint test verify links status logs build slots-render slots-probe slots-run slots-status slots-verify slots-livecheck slots-apply slots-stop

help:
	@printf '%s\n' \
		'Targets:' \
		'  make lint          Shell syntax, ShellCheck, Python compile, devcontainer JSON' \
		'  make test          Unit and isolated integration tests' \
		'  make verify        End-to-end check of the legacy two-node setup' \
		'  make slots-render  Render/validate the multi-slot Xray config' \
		'  make slots-probe   Run the measured TCP/handshake/throughput ladder' \
		'  make slots-run     Run the per-slot state machines in the foreground' \
		'  make slots-status  Show per-slot state and recovery metrics' \
		'  make slots-verify  Run the Appendix D checklist (pass --live for live checks)' \
		'  make slots-livecheck  Public VLESS + UDP DNS check per slot' \
		'  make slots-apply   Start per-slot Xray ingress and srv.us tunnels (opt-in)' \
		'  make slots-stop    Stop multi-slot processes' \
		'  make links         Print the generated legacy VLESS links' \
		'  make status        Show the current legacy VPN Gate status' \
		'  make logs          Print recent supervisor logs' \
		'  make build         Build the devcontainer image'

lint:
	@command -v shellcheck >/dev/null || { echo 'shellcheck is required (apt install shellcheck)' >&2; exit 1; }
	@for f in $(SHELL_SCRIPTS); do bash -n "$$f"; done
	shellcheck --severity=warning $(SHELL_SCRIPTS)
	@if [ -n "$(PYTHON_SCRIPTS)" ]; then python3 -m py_compile $(PYTHON_SCRIPTS); fi
	@jq -e . $(DEVCONTAINER_DIR)/devcontainer.json >/dev/null
	@echo 'lint: ok'

test:
	PYTHONPATH=$(DEVCONTAINER_DIR) python3 -m unittest discover -s tests -t . -v

verify:
	bash $(DEVCONTAINER_DIR)/verify.sh

links:
	@cat VLESS-LINK.txt

status:
	@cat .node-state/vpngate/status.json

logs:
	@tail -n 40 .node-state/vpngate-supervisor.log .node-state/supervisor.log 2>/dev/null || true

slots-render:
	$(SLOT_PY) render

slots-probe:
	$(SLOT_PY) probe

slots-run:
	$(SLOT_PY) run

slots-status:
	$(SLOT_PY) status

slots-verify:
	$(SLOT_PY) --countries US,JP,KR verify

slots-livecheck:
	$(SLOT_PY) --countries US,JP,KR livecheck

slots-apply:
	$(SLOT_PY) apply

slots-stop:
	$(SLOT_PY) stop

build:
	docker build -t srvus-vless-node:dev $(DEVCONTAINER_DIR)
