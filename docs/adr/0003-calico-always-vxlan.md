# ADR 0003: Calico always-VXLAN over the protected network

- Status: accepted
- Date: 2026-12

## Context

Calico's default `custom-resources.yaml` uses `VXLANCrossSubnet`: on the same L2 subnet pods are routed natively (pod IP as the source and destination on the wire), and only cross-subnet traffic is encapsulated. All three VMs share the cluster subnet.

## Decision

`encapsulation: VXLAN`, `bgp: Disabled`, `nodeAddressAutodetectionV4.interface: cluster0`, `mtu: 1400`.

## Consequences

- Every pod packet between nodes is a node-IP → node-IP UDP datagram and therefore matches the transport-mode selectors. With CrossSubnet, native pod packets would match no SA and the guard would drop them: pod networking would break, correctly but confusingly.
- 50 bytes of VXLAN overhead on top of ESP. The pod MTU is set explicitly because Calico's auto-detection does not account for ESP (`docs/ipsec-design.md` section 5).
- Autodetection is pinned so that Calico can never choose `mgmt0` or `wl0` as the underlay.
