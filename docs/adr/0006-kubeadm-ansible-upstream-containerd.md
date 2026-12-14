# ADR 0006: kubeadm + Ansible (not Kubespray), upstream containerd

- Status: accepted
- Date: 2026-12

## Context

The cluster is three nodes with an unusual underlay requirement: IPsec must be complete before any Kubernetes component starts, and node IPs must be on a specific interface.

## Decision

Small, readable Ansible roles call `kubeadm` with versioned configuration files (v1beta4). containerd and runc come from upstream GitHub releases with checksum verification. Kubernetes packages come from `pkgs.k8s.io` for the pinned minor version and are held.

## Consequences

- Every step can be read in a few hundred lines. `kubeadm config validate` runs before `init` and `join`.
- The containerd in Ubuntu 24.04's archive lags upstream, and current Kubernetes releases target the containerd 2.x line. This repository therefore installs a pinned upstream 2.x release and verifies its checksum.
- Upgrades are deliberate (`docs/operations.md`). The repository does not automate `kubeadm upgrade`.
- Rejected: Kubespray. It is capable, but it would own the network and node preparation that this design needs to order around IPsec, and its defaults lag the pinned versions.
