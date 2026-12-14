# Changelog

All notable changes are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [1.0.0] - 2026-12-13

### Added

- Ansible automation for one KVM host with three Ubuntu 24.04 VMs (control plane + two workers), cloud-init with stable NIC names, and optional CPU pinning, NUMA and 1 GiB hugepages.
- strongSwan IKEv2 full mesh: transport-mode node SAs and tunnel-mode workload-plane SAs, ECDSA P-384 PKI with node-generated keys, optional RFC 8784 PPK.
- Fail-closed `ipsec_guard` nftables table loaded before the network.
- Kubernetes 1.37 with kubeadm, containerd 2.3, Calico 3.33 (always-VXLAN), Multus 4.3, and per-node workload-plane attachments.
- Hub-transit variant (`inventory/examples/hub-transit.yml`).
- Offline render mode and a network-namespace test harness, plus CI.
- Day-2 playbooks: certificate rotation, worker rebuild, kubeconfig fetch, destroy.
