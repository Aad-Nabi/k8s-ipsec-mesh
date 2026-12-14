# ADR 0001: IPsec terminates in each VM's root namespace, not in pods

- Status: accepted
- Date: 2026-12

## Context

Containerised applications need protected connectivity between VMs. IKE could run in three places: in a sidecar per pod, in a DaemonSet with `hostNetwork`, or as a system service on each VM.

## Decision

strongSwan runs as a systemd service (`charon-systemd` + swanctl) in each VM's root network namespace, configured by Ansible. Kubernetes never manages it.

## Consequences

- One IKE_SA per node pair instead of one per pod. Tunnels survive pod restarts, rescheduling and CNI restarts.
- IPsec is up **before** kubeadm runs, so the cluster bootstraps over an encrypted network and never needs an "unencrypted first" phase.
- Selectors refer to stable addresses: node IPs, and fixed workload subnets. Pod IPs and ClusterIPs never appear in selectors (pod IPs change; ClusterIPs are DNATed before the XFRM lookup).
- A Kubernetes outage, or a broken CNI upgrade, cannot take the encryption layer down, and the reverse is also true.
- Rejected: per-pod sidecars. They need NET_ADMIN in application pods, produce n × m tunnels, and add a lifecycle coupling. Acceptable for an in-cluster test, not as the architecture.
- Rejected: a `hostNetwork` DaemonSet. It would work, but it puts the cluster's own transport security under the control of the cluster it protects (chicken-and-egg at bootstrap and on upgrades).
