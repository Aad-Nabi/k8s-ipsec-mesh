# ADR 0004: A fail-closed nftables guard independent of the IKE daemon

- Status: accepted
- Date: 2026-12

## Context

strongSwan trap policies drop matching packets until an SA exists. But they exist only while charon is running and only for traffic that matches a selector. A clean `systemctl stop strongswan` removes them. A selector typo, or a NATed flow with an unexpected source, is never matched at all.

## Decision

Each node loads `table inet ipsec_guard` from its own oneshot unit (`ipsec-guard.service`). It is ordered before `network-pre.target`, strongSwan and the kubelet, after `nftables.service`, and has no `ExecStop`. On `cluster0` the guard allows inbound only IKE, ESP and decrypted payloads, and outbound (at postrouting, after SNAT) only IKE, ESP and packets with an XFRM route. It also polices workload-plane forwarding.

## Consequences

- Two independent fail-closed layers. The netns test verifies each one on its own (guard removed; charon killed).
- The guard only drops, uses its own table, and replaces itself atomically. It never interferes with Calico's or kube-proxy's chains and never runs `flush ruleset`.
- Operators must not `systemctl restart nftables` on these nodes (Ubuntu's default ruleset starts with `flush ruleset`). This is documented in troubleshooting; mask the unit if it is unused.
- Debugging needs one extra place to look. Every drop rule has a counter and a comment.
