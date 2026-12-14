# ADR 0002: Transport-mode node mesh plus a tunnel-mode workload plane

- Status: accepted
- Date: 2026-12

## Context

Two kinds of traffic cross between the VMs:

1. Kubernetes itself (API, kubelet, DNS) and pod-to-pod traffic, all of which travels between **node addresses** once Calico encapsulates it in VXLAN.
2. Workloads that need **fixed, routable addresses** visible to peers (classically RAN ↔ core interfaces, or anything that peers by IP), attached through Multus.

## Decision

Each IKE_SA carries:

- `<tunnel>-node`: **transport mode**, node IP/32 ↔ node IP/32, all protocols.
- `<tunnel>-wl`: **tunnel mode**, workload /24 ↔ workload /24. The VM acts as the security gateway for its `wl0` subnet.

## Consequences

- Everything between the nodes is covered by just two selectors per pair. Transport mode saves the 20-byte outer header where the endpoints are the hosts themselves.
- The workload plane follows the standard gateway model (RFC 4301 tunnel mode), so a future external peer (a physical radio unit, another site) uses the same configuration shape.
- Pods on the workload plane must be scheduled on the node that owns their /24 (one NetworkAttachmentDefinition per node).
- Rejected: a single tunnel-mode SA per pair covering node IPs too. It works, but costs 20 bytes on every pod packet for no added protection.
- Rejected: Calico WireGuard. It encrypts pod traffic only, offers no IKEv2/certificates/PPK, and does not cover the workload plane or the host-to-host control traffic.
