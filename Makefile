SHELL := /bin/bash
DEVCONTAINER_DIR := .devcontainer
SHELL_SCRIPTS := $(wildcard $(DEVCONTAINER_DIR)/*.sh)
PYTHON_SCRIPTS := $(wildcard $(DEVCONTAINER_DIR)/*.py)

.DEFAULT_GOAL := help
.PHONY: help lint verify links status logs build

help:
	@printf '%s\n' \
		'Targets:' \
		'  make lint     Shell syntax, ShellCheck, Python compile, devcontainer JSON' \
		'  make verify   End-to-end check of both nodes (run inside the Codespace)' \
		'  make links    Print the generated VLESS links' \
		'  make status   Show the current VPN Gate status' \
		'  make logs     Print recent supervisor logs' \
		'  make build    Build the devcontainer image'

lint:
	@command -v shellcheck >/dev/null || { echo 'shellcheck is required (apt install shellcheck)' >&2; exit 1; }
	@for f in $(SHELL_SCRIPTS); do bash -n "$$f"; done
	shellcheck --severity=warning $(SHELL_SCRIPTS)
	@if [ -n "$(PYTHON_SCRIPTS)" ]; then python3 -m py_compile $(PYTHON_SCRIPTS); fi
	@jq -e . $(DEVCONTAINER_DIR)/devcontainer.json >/dev/null
	@echo 'lint: ok'

verify:
	bash $(DEVCONTAINER_DIR)/verify.sh

links:
	@cat VLESS-LINK.txt

status:
	@cat .node-state/vpngate/status.json

logs:
	@tail -n 40 .node-state/vpngate-supervisor.log .node-state/supervisor.log 2>/dev/null || true

build:
	docker build -t srvus-vless-node:dev $(DEVCONTAINER_DIR)
