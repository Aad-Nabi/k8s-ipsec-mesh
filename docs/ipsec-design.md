# IPsec design

This document is the reference for everything strongSwan, XFRM and nftables do in this repository. The rendered configuration for any node can be inspected without a VM: run `make render` and look in `build/<node>/etc/`.

## 1. Goals

1. **Confidentiality and integrity for all traffic between the three VMs.** This covers the Kubernetes control plane, kubelet, DNS, pod-to-pod traffic, and any fixed-address workload traffic.
2. **Mutual authentication of nodes** with certificates from a CA that only this lab trusts.
3. **Fail closed.** No configuration error, daemon failure or race at boot may cause clear text on the cluster network.
4. **No coupling to pod lifecycles.** Tunnels belong to the VMs, not to pods.
5. **Testable offline.** The same rendered files that go to the VMs can be loaded into network namespaces in CI.

## 2. Topology

Three nodes, three IKE_SAs: a full mesh, one IKE_SA per unordered pair.

| Tunnel | Initiator | Responder | Default CHILD_SAs |
|---|---|---|---|
| `cp1-w1` | k8s-w1 | k8s-cp1 | `cp1-w1-node`, `cp1-w1-wl` |
| `cp1-w2` | k8s-w2 | k8s-cp1 | `cp1-w2-node`, `cp1-w2-wl` |
| `w1-w2` | k8s-w1 | k8s-w2 | `w1-w2-node`, `w1-w2-wl` |

The table is data in `inventory/group_vars/all/ipsec.yml` (`ipsec_tunnels`). `playbooks/00-preflight.yml` asserts that every pair of nodes has exactly one tunnel. A missing pair would mean that pair's traffic has no SA, and the guard would drop it.

### 2.1 Why fixed initiator/responder roles

If both ends use `start_action = start`, both initiate at boot and you get two IKE_SAs with duplicate CHILD_SAs (strongSwan copes, but it costs rekeys, confuses monitoring and doubles state). Here:

| Setting | Initiator | Responder | Why |
|---|---|---|---|
| `start_action` | `trap\|start` | `trap` | Both install trap policies (fail closed). Only the initiator connects at load time. |
| `dpd_action` | `restart` | `trap` | The initiator re-establishes; the responder falls back to its trap policies. |
| `close_action` | `start` | `trap` | Same logic when the peer deletes an SA. |
| `keyingtries` | `0` | `0` | Never give up on an always-on link. |
| `unique` | `replace` | `replace` | A rebooted peer with the same identity replaces stale state immediately. |

**Boot race.** If an initiator loads its configuration before its responder has loaded its own, the responder answers `NO_PROPOSAL_CHOSEN` ("no IKE config found") and the initial `start` is lost. The trap policy would recover on the next packet, but at provisioning time there may be no traffic yet. The last task of the `strongswan` role therefore runs on all nodes together: it lists the SAs, re-initiates every CHILD_SA this node initiates that is not `INSTALLED`, and loops until the node's full expected set is installed. The netns test harness reproduces the race and the recovery.

## 3. CHILD_SAs and traffic selectors

### 3.1 `<tunnel>-node`: transport mode, node to node

```
mode      = transport
local_ts  = <own cluster IP>/32
remote_ts = <peer cluster IP>/32        # all protocols, all ports
```

This carries everything Kubernetes sends between nodes: API server (6443), kubelet (10250), etcd client traffic (to the single control plane), CoreDNS, kube-proxy-routed NodePorts, and **Calico VXLAN** (UDP 4789, node IP to node IP), so all pod-to-pod traffic between nodes is inside ESP as well. Transport mode adds no outer IP header, which saves 20 bytes per packet compared with tunnel mode for the same protection, because the endpoints *are* the protected hosts.

IKE itself (UDP 500) also matches these selectors. charon exempts its own sockets with per-socket bypass policies, so IKE is never encrypted by the SA it negotiates.

### 3.2 `<tunnel>-wl`: tunnel mode, workload subnet to workload subnet

```
mode      = tunnel
local_ts  = <own workload /24>          # e.g. 10.251.2.0/24
remote_ts = <peer workload /24>         # e.g. 10.251.3.0/24
```

This is the security-gateway pattern (RFC 4301 tunnel mode between gateways). The VM is the gateway for its workload subnet, and pods on `wl0` keep stable, routable addresses that appear in the selectors. Pod IPs from Calico must **not** be used in selectors (they change), and nor may ClusterIPs (kube-proxy DNATs them before the XFRM lookup, so a ClusterIP in a selector never matches).

### 3.3 Selector hygiene

- **No overlap.** Each packet must match exactly one SA. The node selectors are /32 ↔ /32 in the cluster CIDR; the workload selectors are inside 10.251.0.0/16. These sets are disjoint.
- **Narrowing.** Both ends use identical selectors. The responder log line `config: X, received: X => match: X` confirms it, and the test harness asserts there are no `TS_UNACCEPTABLE` results.
- **Routing is not policy.** The workload routes (`10.251.3.0/24 via 10.250.10.13`) only make the kernel choose `cluster0`. The XFRM policy decides the SA and the outer destination. That is why the hub-transit variant needs no routing change.

## 4. Cryptography

| Item | Value | Notes |
|---|---|---|
| IKE | `aes256gcm16-prfsha384-ecp384` | AEAD, SHA-384 PRF, ECDH P-384 |
| ESP | `aes256gcm16-ecp384` | AEAD. The `ecp384` group gives PFS on every CHILD_SA rekey. The first CHILD_SA (inside IKE_AUTH) derives its keys from the IKE_SA, as RFC 7296 requires. |
| Authentication | ECDSA P-384 certificates, SHA-384 signatures | Identities are DNS SANs: `<node>.ipsec.lab.internal` |
| Lifetimes | IKE rekey 4 h, CHILD rekey 1 h | strongSwan adds jitter (`rand_time`) by default |
| Anti-replay | `replay_window = 1024` | VXLAN over multi-queue virtio reorders packets. The default window of 32 turns reordering into drops. |
| Optional | RFC 8784 PPK, `ppk_required = yes` | A post-quantum preshared key mixed into the IKE key schedule, per tunnel |

This suite matches the CNSA 1.0 profile for IPsec. On Ubuntu 24.04's strongSwan 5.9.13, ML-KEM hybrid key exchange (RFC 9370) is not available; it arrived in strongSwan 6.x. The PPK option is the supported way to add post-quantum protection to IKE on this release.

### 4.1 Enabling PPK

```yaml
# inventory/group_vars/all/vault.yml  (ansible-vault encrypt it)
ipsec_ppk_enabled: true
ipsec_ppk_secrets:
  cp1-w1: "0x<64 hex digits from: openssl rand -hex 32>"
  cp1-w2: "0x..."
  w1-w2: "0x..."
```

`make preflight` refuses short or missing keys. After `make ipsec`, `swanctl --list-sas` shows `.../ECP_384/PPK` on every IKE_SA. Because `ppk_required = yes`, a peer without the key fails to authenticate rather than falling back. `make test-ipsec VARIANT=ppk` exercises this with public test keys from `tests/ppk-test-vars.yml`.

## 5. MTU budget

| Path | Overhead | Effective MTU on a 1500-byte cluster network |
|---|---|---|
| Node to node, transport ESP (AES-GCM) | SPI 4 + seq 4 + IV 8 + pad 0–3 + trailer 2 + ICV 16 = **34–37** | ~1463 for node-originated TCP (PMTU handles it) |
| Pod to pod, VXLAN inside transport ESP | 50 + 37 = **87** | 1413, configured as `calico_mtu: 1400` |
| Workload plane, tunnel ESP | 20 + 37 = **57** | 1443, configured as `workload_mtu: 1400` |

Raise `lab_networks.cluster.mtu` to 9000, with `calico_mtu` and `workload_mtu` to about 8900, if the host bridge is the only hop (it is on a single server). For a single host this is safe, and it cuts the per-packet cost of ESP substantially.

**Why Calico must use `encapsulation: VXLAN`:** with `VXLANCrossSubnet`, same-subnet nodes route pod traffic natively, with pod IPs as source and destination. That traffic matches no selector, so it would be sent in clear text. The guard drops it, which breaks pod networking in a way that is hard to diagnose. Always-VXLAN keeps every pod packet node-IP to node-IP.

## 6. The guard (`table inet ipsec_guard`)

Rendered per node from `roles/ipsec_guard/templates/guard.nft.j2`:

```
input        (iif cluster0)   accept: meta ipsec exists | IKE from peers | ESP from peers
                              drop:   everything else          (counter "clear text received ...")
forward                       drop:   workload src from cluster0 without secpath
                              drop:   workload dst to cluster0 without XFRM route
                              [hub]   accept: SA -> SA transit only
                              drop:   any other cluster0 -> cluster0 transit
postrouting  (oif cluster0,   accept: ESP | rt ipsec exists | IKE to peers
              after SNAT)     drop:   everything else          (counter "clear text would leave ...")
```

Properties:

- **Independent of charon.** If charon is stopped, the kernel policies disappear and nothing would stop clear text except this table. The netns test kills charon and checks that the LAN sees nothing.
- **Independent of the trap policies.** If a selector is wrong, or a flow is NATed to an address no selector covers, the trap policies do not match it. The test also removes the guard and checks that the trap policies alone leak nothing, so each layer is verified on its own.
- **Order and coexistence.** The guard uses its own table at priority `filter - 5` (input/forward) and `srcnat + 10` (postrouting). It only drops, so it never short-circuits Calico's or kube-proxy's chains. It is replaced atomically (`table` / `delete table` / `table {...}` in one transaction) and never runs `flush ruleset`. Ubuntu's default `/etc/nftables.conf`, which `nftables.service` loads, starts with `flush ruleset`. That would wipe Calico's and kube-proxy's rules, which is why the guard has its own unit and `nftables.service` is left disabled.
- **Boot ordering.** `ipsec-guard.service` is `WantedBy=sysinit.target`, `Before=network-pre.target strongswan.service kubelet.service`, and deliberately has no `ExecStop`.
- **Observability.** Every drop rule has a counter and a comment: `sudo nft list table inet ipsec_guard`.

Break glass (console only, you are opening the network): `nft delete table inet ipsec_guard`.

## 7. Hub-transit variant

`inventory/examples/hub-transit.yml` keeps the same three IKE_SAs but splits k8s-w2's workload /24:

| Destination on k8s-w2 | Path from k8s-w1 | CHILD_SAs |
|---|---|---|
| 10.251.3.0/25 ("control") | via k8s-cp1: decrypt, policy check, re-encrypt | `cp1-w1-transit` → `cp1-w2-transit` |
| 10.251.3.128/25 ("user plane") | direct | `w1-w2-wl` |

This mirrors a security-gateway deployment in which signalling is anchored or inspected centrally while bulk user-plane traffic takes the shortest path. The guard on the hub gets one extra rule that accepts `cluster0 → cluster0` forwarding only when the packet arrived in an SA **and** leaves in an SA. Selectors stay disjoint, and the test harness exercises both halves.

Trade-off: a reboot or `kubeadm upgrade` of the hub interrupts the transit prefixes. Keep the hub role on a node whose maintenance you control, or keep the default mesh.

```bash
make render VARIANT=hub && sudo tests/netns-ipsec-test.sh build-hub
ansible-playbook playbooks/30-ipsec.yml -e @inventory/examples/hub-transit.yml
```

## 8. PKI

- The CA is ECDSA P-384, `CA:TRUE, pathlen:0`, keyCertSign and cRLSign, valid for 5 years. It lives in `.pki/` on the controller (git-ignored, mode 0700).
- Node certificates: CN and DNS SAN `<node>.ipsec.lab.internal`, IP SAN = cluster IP, digitalSignature, EKU serverAuth and clientAuth, valid for 1 year, **renewed automatically when less than 30 days remain** on any run of the `ipsec_pki` role.
- Node keys are generated on the node in `/etc/swanctl/private/` (0600). Ansible fetches only the CSR.
- Each connection pins `remote.id` (the expected peer identity) and `remote.cacerts` (only this CA). A certificate from any other CA, or for another node name, is rejected. The harness checks that no `AUTHENTICATION_FAILED` occurs with the real certificates.
- **No name constraints** on the CA. strongSwan 5.9.13 treats several permitted DNS constraints as a logical AND instead of OR (fixed in 5.9.14), which rejects valid leaves. If you sign from an enterprise PKI, use an IPsec-only intermediate with at most one permitted domain.
- Revocation: with a 1-year lifetime and a closed set of three identities, the practical revocation step is to re-issue (`make rotate-certs`) and, if a node is compromised, to rotate the CA. Add `crl_uris` to the certificates if your PKI publishes CRLs.

## 9. Threat model

| Threat | Mitigation |
|---|---|
| Eavesdropping on the cluster bridge (another guest, a mirrored port, a future inter-host link) | All IP traffic between nodes is ESP. The guard drops anything else. |
| Spoofed packets from a host without keys | The guard input chain drops clear text. ESP without a valid SA is dropped by the kernel. |
| Rogue node with a certificate from another CA | `cacerts` pinning, `remote.id` pinning |
| Downgrade to weaker proposals | Only the single configured suite is offered and accepted. |
| Future quantum adversary recording traffic now | Optional RFC 8784 PPK. Plan a move to ML-KEM when the platform ships strongSwan 6. |
| Daemon crash, misconfiguration or boot race | Two independent fail-closed layers, plus bring-up and verification steps |
| Compromise of the hypervisor | **Out of scope.** The host can read guest memory. IPsec protects the network, not the host. |
| Compromise of a node | Out of scope for IPsec. Use Kubernetes RBAC, Pod Security admission, and NetworkPolicy (Calico enforces it) inside the cluster. |
