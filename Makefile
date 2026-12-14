# kvm-k8s-ipsec-mesh - three Kubernetes VMs on one KVM host, IPsec between them.
#
#   make help
SHELL := /bin/bash
.DEFAULT_GOAL := help

ANSIBLE   ?= ansible-playbook
INVENTORY ?= inventory/hosts.yml
EXTRA     ?=
AP         = $(ANSIBLE) -i $(INVENTORY) $(EXTRA)
VARIANT   ?=
BUILD_DIR ?= $(CURDIR)/build$(if $(VARIANT),-$(VARIANT),)

.PHONY: help deps lint render test-ipsec test-ipsec-all preflight hypervisor nodes ipsec \
        kubernetes addons verify all rotate-certs rebuild-vm destroy kubeconfig clean

help: ## Show this help
	@awk 'BEGIN{FS=":.*## "} /^[a-zA-Z_-]+:.*## /{printf "  \033[1m%-16s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# --- tooling -----------------------------------------------------------------
deps: ## Install the Ansible collections
	ansible-galaxy collection install -r requirements.yml

lint: ## yamllint + ansible-lint (production profile) + shellcheck
	yamllint -s .
	ansible-lint -p
	shellcheck -x scripts/*.sh tests/*.sh
	@for p in playbooks/*.yml; do $(ANSIBLE) -i $(INVENTORY) --syntax-check $$p >/dev/null || exit 1; done
	@echo "lint: OK"

# --- offline tests (no VMs) --------------------------------------------------
render: ## Render IPsec/guard/netplan configs into build/ (VARIANT=hub|ppk for the examples)
	$(AP) playbooks/render.yml -e render_dir=$(BUILD_DIR) \
	  $(if $(filter hub,$(VARIANT)),-e @inventory/examples/hub-transit.yml,) \
	  $(if $(filter ppk,$(VARIANT)),-e @tests/ppk-test-vars.yml,)

test-ipsec: render ## Load the rendered configs into network namespaces and test them (sudo)
	sudo tests/netns-ipsec-test.sh $(BUILD_DIR)

test-ipsec-all: ## test-ipsec for the mesh, hub-transit and PPK variants
	$(MAKE) test-ipsec
	$(MAKE) test-ipsec VARIANT=hub
	$(MAKE) test-ipsec VARIANT=ppk

# --- build ---------------------------------------------------------------------
preflight: ## Validate the inventory (no changes)
	$(AP) playbooks/00-preflight.yml

hypervisor: ## KVM/libvirt, networks and the three VMs
	$(AP) playbooks/10-hypervisor.yml

nodes: ## Guest OS baseline and workload-plane networking
	$(AP) playbooks/20-node-base.yml

ipsec: ## nftables guard, PKI and the strongSwan mesh
	$(AP) playbooks/30-ipsec.yml

kubernetes: ## containerd, kubeadm init/join, Calico
	$(AP) playbooks/40-kubernetes.yml

addons: ## Node labels, Multus and the workload-plane attachments
	$(AP) playbooks/50-addons.yml

verify: ## Prove the result: SAs, no clear text, pod + workload traffic
	$(AP) playbooks/90-verify.yml

all: ## Everything above, in order (playbooks/site.yml)
	$(AP) playbooks/site.yml

# --- day 2 -----------------------------------------------------------------------
kubeconfig: ## Fetch admin.conf to ./kubeconfig (server = control-plane mgmt IP)
	$(AP) playbooks/fetch-kubeconfig.yml

rotate-certs: ## Re-issue all IPsec certificates (add EXTRA="-e ipsec_rotate_reauth=true" to re-key now)
	$(AP) playbooks/rotate-ipsec-certs.yml

rebuild-vm: ## Destroy and recreate one guest: make rebuild-vm VM=k8s-w2
	@test -n "$(VM)" || { echo "usage: make rebuild-vm VM=<name>"; exit 1; }
	$(AP) playbooks/rebuild-vm.yml -e rebuild_vm=$(VM) -e confirm_rebuild=yes

destroy: ## Delete all three VMs, their disks and the lab networks
	$(AP) playbooks/destroy.yml -e confirm_destroy=yes

clean: ## Remove rendered test output (keeps the lab CA in .pki/)
	rm -rf build build-*
