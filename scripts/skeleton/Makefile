# Your project: your device's firmware, your app and your tenant, side by side.
# `make help` shows where each part runs and the targets that put it there.
# Windows PowerShell: project.ps1 has the same targets.
#
# Plain recipes, one shell per line: macOS ships GNU make 3.81.
SHELL := /bin/bash

# This tenant's name, from infra/terraform.tfvars.
TENANT := $(shell sed -n 's/^tenant_name *= *"\(.*\)"/\1/p' infra/terraform.tfvars 2>/dev/null)

APP    ?= my-app
DEVICE ?= pico-1
HOST   ?=
ENGINE ?= podman
# The site's backend workload is x86-64; a Raspberry Pi at home is arm64.
ARCH   ?= $(if $(HOST),arm64,amd64)

# terraform in infra/, with the state store's credentials once
# `make -C infra state-backend` has written them.
TF = set -a; if [[ -f infra/.backend.env ]]; then . infra/.backend.env; fi; set +a; terraform -chdir=infra

export APP ENGINE ARCH HOST

.PHONY: help tenant flash firmware-config app run deploy logs

help:
	@echo "Project for Deevnet tenant $(or $(TENANT),<none: no tenant_name in infra/terraform.tfvars>)"
	@echo
	@echo "Where each part runs:"
	@echo "  firmware/  your device (a Pico W here), on your tenant's Wi-Fi, talking to the broker"
	@echo "  app/       your tenant's backend workload at the site, a VM that is yours:"
	@echo "             backend.$(or $(TENANT),<tenant>).mobile.deevnet.net"
	@echo "             (later a Pi or server of your own: see Take It Home in the guide)"
	@echo "  infra/     the Deevnet API: declares your tenant, its Wi-Fi, broker accounts and backend"
	@echo
	@echo "  make tenant                 terraform apply in infra/ (needs DEEVNET_API_TOKEN)"
	@echo "  make flash [DEVICE=pico-1]  put firmware/ on the Pico W plugged in here, with its"
	@echo "                              Wi-Fi and broker login from your tenant"
	@echo "  make app                    build app/ as a container image ($(APP), linux/$(ARCH))"
	@echo "  make run                    run the app here, on your computer, against the site"
	@echo "  make deploy                 the app onto your backend workload at the site, under systemd"
	@echo "  make deploy HOST=you@bench1.local"
	@echo "                              the same, onto a backend of your own (arm64 by default)"
	@echo "  make logs [HOST=...]        follow the app's output on the backend"
	@echo
	@echo "Each step by hand: https://deevnet.github.io/deevnet-docs/docs/runbook/tenant/"

tenant:
	$(MAKE) -C infra apply

# The device's settings, from your tenant: firmware/secrets.py (Wi-Fi and its
# broker login; secret, gitignored) and the Deevnet Root CA in the DER form
# MicroPython reads.
firmware-config:
	@$(TF) output -json flash | python3 firmware/write-secrets.py "$(TENANT)" "$(DEVICE)" infra/deevnet-root-ca.pem firmware

flash: firmware-config
	mpremote mip install umqtt.simple
	mpremote cp firmware/deevnet-root-ca.der firmware/secrets.py firmware/main.py :
	mpremote reset

app:
	$(ENGINE) build --platform linux/$(ARCH) -t $(APP) app

# Your computer on DVNTM-TD reaches the broker just as the backend does.
run: app
	@umask 077; $(TF) output -raw kit_env > .kit.env
	$(ENGINE) run --rm -it --name $(APP) --env-file .kit.env -e MQTT_CA_FILE=/kit/deevnet-root-ca.pem \
	  -v "$(CURDIR)/infra/deevnet-root-ca.pem:/kit/deevnet-root-ca.pem:ro" $(APP); rc=$$?; rm -f .kit.env; exit $$rc

deploy: app
	@$(TF) output -json backend > .backend.json
	@umask 077; if [[ -z "$(HOST)" ]]; then $(TF) output -raw kit_env > .kit.env; fi
	bash app/deploy.sh; rc=$$?; rm -f .kit.env .backend.json; exit $$rc

logs:
	@$(TF) output -json backend > .backend.json
	@bash app/deploy.sh logs; rc=$$?; rm -f .backend.json; exit $$rc
