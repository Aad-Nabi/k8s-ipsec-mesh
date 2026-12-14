# kvm-k8s-ipsec-mesh

**Three Kubernetes VMs on a single KVM server, with every packet between them inside IKEv2/IPsec.**

One control-plane VM and two worker VMs are built on one Ubuntu 24.04 host with libvirt. A full mesh of strongSwan IKEv2 tunnels connects them. Kubernetes (kubeadm + Calico) runs on top of that encrypted underlay. An nftables guard on every node drops anything that is not IKE or ESP, so a missing tunnel blocks traffic and nothing leaks in clear text. Everything is Ansible, idempotent, and driven from one inventory.

[![CI](https://github.com/OWNER/kvm-k8s-ipsec-mesh/actions/workflows/ci.yml/badge.svg)](https://github.com/OWNER/kvm-k8s-ipsec-mesh/actions/workflows/ci.yml)
![Ubuntu 24.04](https://img.shields.io/badge/Ubuntu-24.04_LTS-E95420)
![Kubernetes 1.37](https://img.shields.io/badge/Kubernetes-1.37-326CE5)
![strongSwan 5.9](https://img.shields.io/badge/strongSwan-5.9_IKEv2-0A6E31)
![License: MIT](https://img.shields.io/badge/License-MIT-blue)

---

## Contents

- [Why](#why)
- [Architecture](#architecture)
- [What gets built](#what-gets-built)
- [Quick start](#quick-start)
- [How the IPsec layer works](#how-the-ipsec-layer-works)
- [Verifying the result](#verifying-the-result)
- [Repository layout](#repository-layout)
- [Testing without VMs](#testing-without-vms)
- [Design decisions](#design-decisions)
- [Limitations](#limitations)
- [Documentation](#documentation)

## Why

On a single server the three VMs share one host bridge. It is tempting to call that "trusted", but the bridge is reachable by anything else that gets attached to it (another guest, a misconfigured interface, a future move of a VM to a second host). This repository treats the inter-VM network as **untrusted**:

- **All node-to-node traffic is encrypted and authenticated**: API server, kubelet, etcd clients, CoreDNS and every pod-to-pod packet (Calico VXLAN). This uses transport-mode ESP between the node addresses.
- **Workloads that need fixed addresses** get a separate routed workload plane (Multus). Those subnets are linked by tunnel-mode ESP, which is the classic security-gateway pattern used, for example, between RAN and 5G-core functions.
- **The design fails closed at two independent layers.** Kernel XFRM trap policies hold packets until an SA exists. An nftables guard drops clear text even when the IKE daemon is stopped, crashed or misconfigured.
- **It is reproducible.** Every stage is an idempotent playbook, and the IPsec layer is tested in CI with no VMs (network namespaces).

## Architecture

```mermaid
flowchart TB
  subgraph HOST["KVM host (Ubuntu 24.04, libvirt) - hypervisor guard: guests cannot open connections to the host"]
    direction TB
    MGMT["k8slab-mgmt  192.168.150.0/24  (NAT)<br/>SSH / Ansible / package egress"]
    CL["k8slab-cluster  10.250.10.0/24  (isolated L2, no host IP)<br/>only IKE + ESP on the wire"]

    subgraph CP["VM1  k8s-cp1  (control plane)"]
      CP_K["kube-apiserver, etcd,<br/>scheduler, controller-manager"]
      CP_S["strongSwan (charon)<br/>+ nft ipsec_guard"]
      CP_W["wl0  10.251.1.0/24"]
    end
    subgraph W1["VM2  k8s-w1  (worker, 'edge')"]
      W1_K["kubelet, Calico, Multus"]
      W1_S["strongSwan (charon)<br/>+ nft ipsec_guard"]
      W1_W["wl0  10.251.2.0/24"]
    end
    subgraph W2["VM3  k8s-w2  (worker, 'core')"]
      W2_K["kubelet, Calico, Multus"]
      W2_S["strongSwan (charon)<br/>+ nft ipsec_guard"]
      W2_W["wl0  10.251.3.0/24"]
    end
  end

  CP_S <== "IKE_SA cp1-w1<br/>node: transport | wl: tunnel" ==> W1_S
  CP_S <== "IKE_SA cp1-w2<br/>node: transport | wl: tunnel" ==> W2_S
  W1_S <== "IKE_SA w1-w2<br/>node: transport | wl: tunnel" ==> W2_S
  CP --- MGMT
  W1 --- MGMT
  W2 --- MGMT
  CP_S --- CL
  W1_S --- CL
  W2_S --- CL
```

| Plane | Network | Protection |
|---|---|---|
| Management | `mgmt0`, libvirt NAT `192.168.150.0/24` | SSH keys only. Not used by Kubernetes. |
| Cluster (node IPs) | `cluster0`, isolated `10.250.10.0/24` | **Transport-mode ESP**, one CHILD_SA per node pair, all protocols |
| Pods | Calico VXLAN `172.24.0.0/16` over `cluster0` | Inside the transport-mode SAs (VXLAN runs node IP to node IP) |
| Services | `172.25.0.0/16` | Resolved to pod or node IPs, so covered by the above |
| Workload plane | `wl0` bridges `10.251.{1,2,3}.0/24` (Multus) | **Tunnel-mode ESP**, subnet to subnet |

## What gets built

| VM | Role | Default size | Addresses (mgmt / cluster / workload) |
|---|---|---|---|
| `k8s-cp1` | kubeadm control plane, IKE responder | 4 vCPU, 8 GiB, 60 GB | .11 / 10.250.10.11 / 10.251.1.0/24 |
| `k8s-w1` | worker ("edge"), initiates two tunnels | 4 vCPU, 8 GiB, 60 GB | .12 / 10.250.10.12 / 10.251.2.0/24 |
| `k8s-w2` | worker ("core") | 4 vCPU, 8 GiB, 60 GB | .13 / 10.250.10.13 / 10.251.3.0/24 |

Pinned versions (`inventory/group_vars/all/versions.yml`): Kubernetes **1.37.4**, containerd **2.3.8**, runc **1.6.0**, Calico **3.33.1** (Tigera operator), Multus **4.3.2** (thick plugin). strongSwan **5.9.13** comes from Ubuntu 24.04. Sizing, CPU pinning, NUMA placement and 1 GiB hugepages are per-VM options (see [docs/performance.md](docs/performance.md)).

## Quick start

**Host requirements:** Ubuntu 24.04 on x86_64 with VT-x/AMD-V enabled, about 12 vCPU / 26 GiB RAM / 200 GB disk free for the defaults, and internet access for packages and images.

```bash
# On the KVM host (it is also the Ansible controller by default)
sudo apt-get install -y python3-venv shellcheck nftables
python3 -m venv ~/.venv/lab && . ~/.venv/lab/bin/activate
pip install ansible-core ansible-lint yamllint
git clone https://github.com/OWNER/kvm-k8s-ipsec-mesh.git && cd kvm-k8s-ipsec-mesh
make deps                                   # Ansible collections
ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519   # if you have no key yet

# Optional: check the IPsec design before building anything (needs sudo)
make lint test-ipsec

# Build: hypervisor -> VMs -> guard/PKI/IPsec -> Kubernetes -> add-ons -> verify
make all          # or stage by stage: make preflight hypervisor nodes ipsec kubernetes addons verify
make kubeconfig && export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide
```

`make all` is safe to run again: every stage converges. To run Ansible from a laptop instead of the host, see [docs/runbook.md section 1](docs/runbook.md#1-prepare-the-controller).

## How the IPsec layer works

**One IKE_SA per node pair (full mesh).** Roles are fixed per tunnel so the two ends never race to create duplicate SAs:

| Tunnel | Initiator | Responder | CHILD_SAs |
|---|---|---|---|
| `cp1-w1` | k8s-w1 | k8s-cp1 | `cp1-w1-node` (transport, 10.250.10.12/32 ↔ .11/32), `cp1-w1-wl` (tunnel, 10.251.2.0/24 ↔ 10.251.1.0/24) |
| `cp1-w2` | k8s-w2 | k8s-cp1 | `cp1-w2-node`, `cp1-w2-wl` |
| `w1-w2` | k8s-w1 | k8s-w2 | `w1-w2-node`, `w1-w2-wl` |

- **Crypto:** IKE `aes256gcm16-prfsha384-ecp384`, ESP `aes256gcm16-ecp384` (PFS on every rekey), ECDSA P-384 certificates. This is a CNSA-aligned suite. Optionally, RFC 8784 **post-quantum preshared keys** can be added per tunnel (`ipsec_ppk_enabled`).
- **PKI:** a private lab CA lives on the controller in `.pki/` (git-ignored). **Node private keys are generated on the node and never leave it**: only the CSR and the certificate move. The peer's identity (DNS SAN) and the trust anchor (`cacerts`) are pinned per connection.
- **Fail closed, layer 1 (kernel):** `start_action = trap` on both ends installs XFRM policies for every selector. Packets that match are dropped (`xfrm_larval_drop`) until the SA exists.
- **Fail closed, layer 2 (nftables, `table inet ipsec_guard`):** on `cluster0` the guard accepts only IKE, ESP and decrypted payloads inbound. Outbound (after NAT) it allows only IKE, ESP and packets that have an XFRM route. It is loaded by `ipsec-guard.service` before the network comes up, never flushes other tables, and has no `ExecStop`.
- **No routing fights:** `charon.install_routes = no`. Netplan owns the workload routes and Calico owns pod routes. `bypass-lan` is explicitly disabled.
- **Always on:** `keyingtries = 0`, `dpd_action = restart` on initiators, `unique = replace`, and a bring-up step that re-initiates any CHILD_SA still missing (which handles the boot race where an initiator starts before its responder).

Full detail, the MTU budget and the threat model are in [docs/ipsec-design.md](docs/ipsec-design.md).

> **Why `encapsulation: VXLAN` and not `VXLANCrossSubnet`?** All nodes share one L2 network. With CrossSubnet, Calico would route pod traffic natively, with pod IPs as the source and destination. That traffic does not match the node-to-node selectors, so the guard would correctly drop it. Always-VXLAN keeps every pod packet node-IP to node-IP and therefore inside ESP.

## Verifying the result

`make verify` runs on every node: it checks that each expected CHILD_SA is `INSTALLED`, that the guard is loaded, and runs a 15-second `tcpdump -Q out` on `cluster0` that must capture **zero** clear-text packets. It then starts one probe pod per node and pings every pod from every other pod, over both Calico and the workload plane.

Useful by hand:

```bash
sudo swanctl --list-sas                       # IKE_SAs and CHILD_SAs, bytes, rekey timers
sudo ip -s xfrm state                         # kernel SAs and counters
sudo nft list table inet ipsec_guard          # drop counters per rule
sudo tcpdump -ni cluster0 -Q out 'not esp and not udp port 500'   # must stay silent
sudo /usr/local/sbin/k8slab-verify-ipsec -i cluster0 cp1-w1-node cp1-w1-wl
```

## Repository layout

```
inventory/
  hosts.yml                    hypervisor + 3 VMs (groups: k8s_control_plane, k8s_workers)
  host_vars/<vm>.yml           addresses, sizing, optional CPU pinning / NUMA / hugepages
  group_vars/all/              lab.yml (networks), ipsec.yml (tunnels, crypto), kubernetes.yml, versions.yml
  examples/                    hub-transit.yml (SEG-style variant), performance-numa.yml
playbooks/                     00-preflight ... 90-verify, site.yml, render.yml, rotate-ipsec-certs.yml,
                               rebuild-vm.yml, fetch-kubeconfig.yml, destroy.yml
roles/
  kvm_host, libvirt_networks, libvirt_vm      hypervisor, networks, cloud-init guests
  node_base, node_network                      guest baseline, wl0 bridge + routes (netplan)
  ipsec_guard, ipsec_pki, strongswan           fail-closed nft table, PKI, swanctl mesh
  k8s_node, k8s_control_plane, k8s_worker      containerd/runc, kubeadm init/join, Calico
  k8s_addons                                   node labels, Multus, per-node NetworkAttachmentDefinitions
scripts/verify-ipsec.sh        on-node proof: SAs installed, guard loaded, no clear-text egress
tests/netns-ipsec-test.sh      the whole IPsec design in network namespaces (CI)
examples/workload-plane/       pods with fixed workload-plane addresses
docs/                          architecture, IPsec design, runbook, operations, troubleshooting, ADRs
```

## Testing without VMs

```bash
make render                 # configs for every node into build/<node>/ (real keys/certs from .pki/)
make test-ipsec             # sudo: one network namespace per node + a shared "LAN" + an attacker
make test-ipsec-all         # also the hub-transit and post-quantum PPK variants
```

The harness runs the **rendered** files unchanged: one `charon` per namespace, the real nftables guard, and routes taken from the rendered netplan file. It then checks:

- every IKE_SA is established with the intended proposal and identities;
- every CHILD_SA is negotiated with the intended selectors and installed;
- pod-to-pod and node-to-node traffic across every pair, while a LAN sniffer sees only ESP and IKE;
- a host without IPsec cannot reach any node;
- with the guard removed, the trap policies alone leak nothing;
- with the IKE daemon killed, the guard alone leaks nothing.

On kernels built without ESP the data-plane checks are reported as skipped, not passed. Details: [docs/testing.md](docs/testing.md).

## Design decisions

Recorded as ADRs in [docs/adr/](docs/adr/):

1. [IPsec terminates in each VM's root namespace, not in pods](docs/adr/0001-ipsec-in-the-vm-not-in-pods.md)
2. [Transport-mode node mesh plus tunnel-mode workload plane](docs/adr/0002-transport-node-mesh-plus-tunnel-workload-plane.md)
3. [Calico always-VXLAN over the protected network](docs/adr/0003-calico-always-vxlan.md)
4. [A fail-closed nftables guard independent of the IKE daemon](docs/adr/0004-fail-closed-nftables-guard.md)
5. [Private CA with node-generated keys](docs/adr/0005-private-ca-node-generated-keys.md)
6. [kubeadm + Ansible (not Kubespray), upstream containerd](docs/adr/0006-kubeadm-ansible-upstream-containerd.md)
7. [Mesh by default, hub transit as an option](docs/adr/0007-mesh-default-hub-transit-optional.md)

## Limitations

- **Single control plane.** `controlPlaneEndpoint` is already a stable DNS name, so adding control-plane nodes or a VIP later does not require re-issuing certificates, but HA is not automated here.
- **One physical host.** The design does not depend on this: the cluster network can be a VLAN between hosts without any change to the IPsec layer. It is simply what the playbooks build.
- **IPv4 only** on the cluster and workload planes (IPv6 link-local is disabled on `cluster0` so it cannot bypass the guard).
- **Lab CA.** For production, sign node CSRs from your own PKI (Vault, step-ca, an offline root). The `ipsec_pki` role isolates that step. strongSwan 5.9.13 (Ubuntu 24.04) evaluates several permitted DNS name constraints as AND (fixed in 5.9.14), so keep intermediates to a single permitted domain.
- **No hardware crypto offload is configured.** AES-NI is used automatically. See [docs/performance.md](docs/performance.md) for ESP throughput notes.

## Documentation

| Document | Contents |
|---|---|
| [docs/architecture.md](docs/architecture.md) | Networks, addressing, packet walks, failure domains |
| [docs/ipsec-design.md](docs/ipsec-design.md) | Selectors, crypto, PKI, MTU budget, guard rules, threat model, hub transit |
| [docs/runbook.md](docs/runbook.md) | Build step by step, with what each stage does and how to check it |
| [docs/operations.md](docs/operations.md) | Certificate rotation, rekeying, Kubernetes and strongSwan upgrades, rebuilding a VM, PPK |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Symptoms → causes → commands |
| [docs/performance.md](docs/performance.md) | CPU pinning, NUMA, hugepages, MTU and jumbo frames |
| [docs/testing.md](docs/testing.md) | Lint, render, the netns harness, CI |

## License

[MIT](LICENSE)
