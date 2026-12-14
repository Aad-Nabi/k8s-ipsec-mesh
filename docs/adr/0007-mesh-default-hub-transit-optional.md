# ADR 0007: Mesh by default, hub transit as an option

- Status: accepted
- Date: 2026-12

## Context

Some deployments want certain traffic between two workers to pass through a central security gateway (inspection, anchoring, or policy), typically control signalling, while bulk user-plane traffic goes direct. Others want the simplest and fastest path for everything.

## Decision

The default is a full mesh: every pair talks directly. The tunnel model supports per-tunnel `workload_children` overrides and a per-node `ipsec_hub_nodes` list. `inventory/examples/hub-transit.yml` routes half of one worker's workload /24 through the control-plane VM and keeps the other half direct, with disjoint selectors.

## Consequences

- The mesh has no single point of failure for worker-to-worker traffic and no double encryption.
- Hub transit costs a decrypt and re-encrypt on the hub, puts that traffic's availability on the hub (a reboot or `kubeadm upgrade` interrupts it), and puts transit load next to etcd. Choose it deliberately.
- Both variants are rendered and tested in CI (`make test-ipsec-all`).
