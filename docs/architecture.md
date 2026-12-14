# Architecture

## 1. Layers

| # | Layer | Built by | Result |
|---|---|---|---|
| 1 | Hypervisor | `roles/kvm_host` | KVM/QEMU, libvirt, the base cloud image (checksum verified), and the hypervisor guard |
| 2 | Networks | `roles/libvirt_networks` | `k8slab-mgmt` (NAT) and `k8slab-cluster` (isolated, no host address) |
| 3 | Guests | `roles/libvirt_vm` | Three cloud-init VMs with stable NIC names, MAC addresses derived from the IPs, optional pinning and hugepages |
| 4 | Guest baseline | `roles/node_base`, `roles/node_network` | Packages, time sync, `/etc/hosts`, the `wl0` workload bridge and routes |
| 5 | IPsec | `roles/ipsec_guard`, `roles/ipsec_pki`, `roles/strongswan` | Fail-closed guard, certificates, strongSwan mesh, waits until every SA is up |
| 6 | Kubernetes | `roles/k8s_node`, `roles/k8s_control_plane`, `roles/k8s_worker` | containerd + runc, kubeadm init and join, Calico (Tigera operator) |
| 7 | Add-ons | `roles/k8s_addons` | Node labels, Multus (thick plugin), one NetworkAttachmentDefinition per node |
| 8 | Proof | `playbooks/90-verify.yml` | SA and guard checks, a clear-text sniff, and cross-node pod traffic |

The order matters in one place: **the IPsec layer is complete before Kubernetes starts.** kubeadm, the kubelet and Calico only ever see an encrypted cluster network. A systemd drop-in orders `kubelet.service` after `ipsec-guard.service` and `strongswan.service`.

## 2. Networks and addressing

```
                     KVM host
   ┌──────────────────────────────────────────────────────────────┐
   │  virbr-k8smgmt 192.168.150.1/24 (NAT, dnsmasq DNS only)       │
   │     │ mgmt0 .11          │ mgmt0 .12           │ mgmt0 .13    │
   │  ┌──┴─────────┐       ┌──┴─────────┐        ┌──┴─────────┐    │
   │  │  k8s-cp1   │       │  k8s-w1    │        │  k8s-w2    │    │
   │  │ wl0 .1.1   │       │ wl0 .2.1   │        │ wl0 .3.1   │    │
   │  └──┬─────────┘       └──┬─────────┘        └──┬─────────┘    │
   │     │ cluster0 .11       │ cluster0 .12        │ cluster0 .13 │
   │  virbr-k8sclu (isolated, no host IP) ── IKE + ESP only ──     │
   └──────────────────────────────────────────────────────────────┘
```

| Name | CIDR | Where | Purpose |
|---|---|---|---|
| mgmt | 192.168.150.0/24 | `mgmt0`, libvirt NAT | SSH/Ansible from the host, package and image downloads, default route |
| cluster | 10.250.10.0/24 | `cluster0`, isolated bridge | Kubernetes node IPs, API endpoint, Calico VXLAN underlay, IKE/ESP |
| pods | 172.24.0.0/16 | Calico IPAM, /26 blocks | Pod network (VXLAN) |
| services | 172.25.0.0/16 | kube-proxy | ClusterIPs; `kubernetes` = 172.25.0.1, CoreDNS = 172.25.0.10 |
| workload | 10.251.0.0/16 | one /24 per node on `wl0` | Fixed-address workload attachments (Multus `bridge` + `static` IPAM) |

Everything is defined once: `inventory/group_vars/all/lab.yml` plus `inventory/host_vars/<node>.yml`. MAC addresses are derived from the last octet of the IP (`52:54:00:01:00:0c` = mgmt .12). cloud-init renames the NICs by MAC (`mgmt0`, `cluster0`), so no template depends on PCI enumeration order.

The API is reached as `k8s-api.lab.internal:6443`, which resolves through `/etc/hosts` to the control plane's cluster IP. The API server certificate also carries the control plane's mgmt IP, so `make kubeconfig` can point a kubeconfig at the hypervisor-reachable address. NodePorts listen only on the cluster network (`nodePortAddresses`).

## 3. Packet walks

### 3.1 Pod on k8s-w1 → pod on k8s-w2 (Calico)

1. The pod (172.24.x.y) sends to 172.24.a.b. Felix routes it to `vxlan.calico`.
2. The VXLAN device wraps it: **outer 10.250.10.12 → 10.250.10.13, UDP 4789**.
3. The outer packet matches XFRM policy `w1-w2-node` (transport, .12/32 ↔ .13/32, any protocol). ESP is added: AES-256-GCM, SPI of that CHILD_SA.
4. The guard's `postrouting` chain sees `rt ipsec exists`, then the resulting ESP packet. Both are accepted.
5. k8s-w2: ESP arrives, is accepted by the guard, and is decrypted. The VXLAN payload has a secpath (`meta ipsec exists`) and is accepted. Calico delivers the inner packet to the pod.

### 3.2 kubelet on k8s-w2 → API server

`10.250.10.13:<ephemeral> → 10.250.10.11:6443`. The same pattern on `cp1-w2-node`. A pod reaching the `kubernetes` Service is DNAT'ed to `10.250.10.11:6443` and SNAT'ed by Calico's `natOutgoing` to the node IP. After that NAT the kernel repeats the XFRM lookup (`nf_xfrm_me_harder`), so the packet still leaves inside `cp1-w2-node`. The guard's `postrouting` hook runs after source NAT precisely so that this case is checked.

### 3.3 Workload pod 10.251.2.10 on k8s-w1 → 10.251.3.10 on k8s-w2

1. The pod's `net1` (Multus `bridge` on `wl0`) has a route `10.251.0.0/16 via 10.251.2.1`.
2. k8s-w1 forwards it. The netplan route `10.251.3.0/24 via 10.250.10.13` picks `cluster0`.
3. XFRM policy `w1-w2-wl` (tunnel, 10.251.2.0/24 ↔ 10.251.3.0/24) matches. The packet is wrapped as **outer 10.250.10.12 → 10.250.10.13 ESP**.
4. k8s-w2 decrypts it and the fwd policy check passes. The guard's `forward` chain requires `meta ipsec exists` for anything from the workload supernet arriving on `cluster0`. The packet is bridged to the pod on `wl0`.

No pod address, workload address or Service address is ever visible on `cluster0`: only node addresses carrying ESP and IKE.

## 4. Process placement

| VM | Kubernetes | IPsec |
|---|---|---|
| k8s-cp1 | etcd, kube-apiserver, kube-scheduler, kube-controller-manager, kubelet (tainted NoSchedule) | Responder for `cp1-w1`, `cp1-w2` |
| k8s-w1 | kubelet, workloads (label `node.k8slab.io/plane=edge`) | Initiator for `cp1-w1`, `w1-w2` |
| k8s-w2 | kubelet, workloads (label `node.k8slab.io/plane=core`) | Initiator for `cp1-w2`, responder for `w1-w2` |

Responders install trap policies too, so both ends fail closed. Only the initiator brings the SA up proactively, which avoids duplicate IKE_SAs from simultaneous initiation.

## 5. Failure domains

| Event | Effect | Recovery |
|---|---|---|
| charon is stopped on a node | On a clean stop charon removes its policies and SAs from the kernel. The guard then drops that node's cluster traffic (fail closed). Kubernetes marks the node unreachable after the usual timeouts. | `systemctl start strongswan`. Initiators re-establish (keyingtries 0, DPD restart). |
| charon crashes (SIGKILL, OOM) | The kernel keeps the installed SAs, so traffic continues until their lifetime ends with no rekey. After that, the result is the same as a clean stop. | systemd restarts the service. `unique = replace` cleans up the stale peer state. |
| A worker VM reboots | Its tunnels go down and are re-initiated at boot. The guard is loaded before the network, so there is no clear-text window. | Automatic |
| The control-plane VM reboots | The API is unavailable for the duration. Worker-to-worker traffic (`w1-w2`) is unaffected. | Automatic |
| Certificate expiry | New IKE_SAs fail authentication. Existing ones survive until rekey or re-authentication. | `make rotate-certs` (renewal is automatic 30 days before expiry on any `make ipsec`) |
| Hypervisor reboot | All VMs autostart in parallel. The bring-up logic and the trap policies converge the mesh. | Automatic |

## 6. Variants

- **Hub transit** (`inventory/examples/hub-transit.yml`): part of the workload plane between the workers is routed through k8s-cp1 (decrypt, inspect or anchor, re-encrypt) while the rest stays direct. See [ipsec-design.md section 7](ipsec-design.md#7-hub-transit-variant).
- **Post-quantum PPK**: RFC 8784 preshared keys mixed into IKEv2 key derivation, per tunnel.
- **Performance profile**: pinned vCPUs on whole cores, strict NUMA placement, 1 GiB hugepages (`docs/performance.md`).
