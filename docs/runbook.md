# Runbook: building the lab

Each stage is one playbook and one `make` target. Every stage is idempotent: re-run it after a failure or a change. Run the stages in order the first time.

| Stage | `make` | Playbook | Typical time |
|---|---|---|---|
| 0 | `preflight` | `00-preflight.yml` | seconds |
| 1 | `hypervisor` | `10-hypervisor.yml` | 5–10 min (image download, 3 × first boot) |
| 2 | `nodes` | `20-node-base.yml` | 2–4 min |
| 3 | `ipsec` | `30-ipsec.yml` | 1–2 min |
| 4 | `kubernetes` | `40-kubernetes.yml` | 8–15 min (image pulls) |
| 5 | `addons` | `50-addons.yml` | 1–2 min |
| 6 | `verify` | `90-verify.yml` | 1–2 min |

## 1. Prepare the controller

**On the KVM host itself (default).** The inventory has `kvm-host` with `ansible_connection: local`.

```bash
sudo apt-get update && sudo apt-get install -y git make python3-venv shellcheck nftables
python3 -m venv ~/.venv/lab && . ~/.venv/lab/bin/activate
pip install ansible-core ansible-lint yamllint
git clone https://github.com/OWNER/kvm-k8s-ipsec-mesh.git && cd kvm-k8s-ipsec-mesh
make deps
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519
```

The user that runs Ansible needs passwordless `sudo` on the host (or add `-K` through `EXTRA="-K"`).

**From a laptop.** Change `inventory/hosts.yml`:

```yaml
    hypervisor:
      hosts:
        kvm-host:
          ansible_host: 203.0.113.10      # your server
          ansible_user: youruser
    k8s_cluster:
      vars:
        ansible_user: "{{ vm_admin_user }}"
        ansible_ssh_common_args: >-
          -o StrictHostKeyChecking=accept-new
          -o ProxyJump=youruser@203.0.113.10
```

The lab CA (`.pki/`) is then created on the laptop. Keep it there or move it to a vault; it is the root of trust for the mesh.

## 2. Adjust the inventory

| What | Where |
|---|---|
| Addresses, sizes, labels of each VM | `inventory/host_vars/k8s-*.yml` |
| Network CIDRs, bridge names, MTU, the SSH key | `inventory/group_vars/all/lab.yml` |
| Tunnels, crypto, PPK, certificate lifetimes | `inventory/group_vars/all/ipsec.yml` |
| Pod/Service CIDRs, Calico MTU, NodePort exposure | `inventory/group_vars/all/kubernetes.yml` |
| Component versions | `inventory/group_vars/all/versions.yml` |

Make sure that `192.168.150.0/24`, `10.250.10.0/24`, `10.251.0.0/16`, `172.24.0.0/16` and `172.25.0.0/16` do not overlap anything the host already routes:

```bash
ip -4 route; virsh net-list --all
```

## 3. Stage 0: preflight

```bash
make preflight
```

This checks that addresses and subnets are unique, names are valid DNS labels, bridge names fit 15 characters, each node pair has exactly one tunnel, hub nodes exist, PPK keys are long enough, and CPU pin lists match the vCPU counts. It changes nothing.

Optionally, prove the IPsec configuration before building anything:

```bash
make test-ipsec        # sudo; see docs/testing.md
```

## 4. Stage 1: hypervisor and guests

```bash
make hypervisor
```

- Installs QEMU/KVM, libvirt, virt-install and xorriso. Fails early without `/dev/kvm`.
- Downloads the Ubuntu 24.04 cloud image and checks it against `SHA256SUMS`.
- Loads the **hypervisor guard** (`k8slab-hostguard.service`): guests may use DNS on the mgmt bridge and answer the host's SSH sessions, but cannot open connections to the host.
- Defines `k8slab-mgmt` (NAT, with DNS names for the three guests) and `k8slab-cluster` (isolated, with no host address).
- For each VM: clones the image to a standalone qcow2 (no backing chain), renders the cloud-init seed (`/var/lib/libvirt/k8slab-seed/<vm>/`, 0700), runs `virt-install --import --cloud-init ...` with any pinning, NUMA and hugepage options, sets autostart, and waits for SSH.

Check:

```bash
virsh list --all
virsh net-list
virsh dumpxml k8s-w1 | grep -E 'vcpupin|numatune|hugepages'    # when the performance profile is used
ssh ops@192.168.150.12 ip -br addr                             # mgmt0, cluster0
```

## 5. Stage 2: guest baseline

```bash
make nodes
```

Waits for cloud-init, asserts that the NIC names are `mgmt0` and `cluster0`, installs the baseline packages, enables time sync (certificate validation depends on it), writes the cluster names into `/etc/hosts`, and adds `/etc/netplan/60-k8slab-workload.yaml`. That file creates the `wl0` bridge with the node's workload gateway address and adds a route to each peer's workload /24 via that peer's cluster IP.

Check:

```bash
ssh ops@192.168.150.12 'ip -br addr show wl0; ip route | grep 10.251'
```

## 6. Stage 3: IPsec

```bash
make ipsec
```

In order:

1. **Guard first.** `/etc/ipsec-guard/guard.nft` is validated with `nft -c`, loaded by `ipsec-guard.service`, and enabled at `sysinit`. From this moment the cluster network accepts only IKE and ESP. Nothing uses it yet, so nothing breaks.
2. **PKI.** The lab CA is created in `.pki/` on the controller (once). Each node generates its P-384 key in `/etc/swanctl/private/` and sends a CSR. The controller signs it, and the certificate and CA are installed in `/etc/swanctl/x509{,ca}/`.
3. **strongSwan.** Installs `charon-systemd` and `strongswan-swanctl`, renders `/etc/strongswan.d/zz-k8slab.conf` and `/etc/swanctl/conf.d/k8slab.conf`, starts `strongswan.service`, then brings the mesh up and **waits until every expected CHILD_SA is installed on every node**.

Check:

```bash
ssh ops@192.168.150.12 sudo swanctl --list-sas
#  cp1-w1: #1, ESTABLISHED, IKEv2, ...
#    AES_GCM_16-256/PRF_HMAC_SHA2_384/ECP_384
#    cp1-w1-node: #1, reqid 1, INSTALLED, TRANSPORT, ESP:AES_GCM_16-256
#    cp1-w1-wl: #2, reqid 2, INSTALLED, TUNNEL, ESP:AES_GCM_16-256/ECP_384
#  w1-w2: #2, ESTABLISHED, IKEv2, ...
ssh ops@192.168.150.12 sudo ping -c2 10.250.10.13                 # over w1-w2-node
ssh ops@192.168.150.12 sudo ping -c2 -I 10.251.2.1 10.251.3.1     # over w1-w2-wl
```

## 7. Stage 4: Kubernetes

```bash
make kubernetes
```

- **All nodes:** disables swap, loads `overlay` and `br_netfilter`, sets the forwarding and bridge sysctls, installs containerd and runc from the upstream releases (checksums verified), switches containerd to the systemd cgroup driver, adds the `pkgs.k8s.io` repository for the pinned minor version, installs and holds `kubelet`, `kubeadm` and `kubectl`, and orders the kubelet after the guard and strongSwan.
- **Control plane:** renders `/etc/kubernetes/kubeadm-init.yaml` (v1beta4: advertise address = cluster IP, `node-ip` = cluster IP, `controlPlaneEndpoint = k8s-api.lab.internal:6443`, NodePorts only on the cluster CIDR), validates it, pre-pulls images, runs `kubeadm init`, then installs Calico through the Tigera operator (`bgp: Disabled`, VXLAN always, MTU 1400, autodetection pinned to `cluster0`) and waits for `tigerastatus/calico` to be `Available`.
- **Workers, one at a time:** a 30-minute bootstrap token and the CA public-key hash are generated on the control plane, then a `JoinConfiguration` (0600, deleted afterwards) is validated and `kubeadm join` runs. The play waits for the node to be `Ready`.

Check:

```bash
make kubeconfig && export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide          # INTERNAL-IP = 10.250.10.x on all three
kubectl get tigerastatus
```

## 8. Stage 5: add-ons

```bash
make addons
```

Applies `node_labels` from `host_vars`, installs Multus (thick plugin; the image is pinned to `v<version>-thick` instead of the moving `snapshot-thick` tag, and the memory limit is raised from the upstream 50Mi), and creates namespace `workload-plane` with one NetworkAttachmentDefinition per node (`wl-k8s-cp1`, `wl-k8s-w1`, `wl-k8s-w2`). See `examples/workload-plane/` for pods that use them.

## 9. Stage 6: verify

```bash
make verify
```

Per node: every expected CHILD_SA is `INSTALLED`, the guard is loaded, and `tcpdump -Q out` on `cluster0` captures no clear text in 15 s. Cluster: all nodes `Ready`, Calico `Available`, one probe pod per node, ping from every pod to every other pod over Calico **and** over the workload plane (`net1`). The probe namespace is removed at the end (`-e verify_keep_pods=true` keeps it).

## 10. kubectl from the hypervisor

Install a matching `kubectl` on the host first (for example `sudo snap install kubectl --classic --channel=1.37/stable`). `make kubeconfig` writes `./kubeconfig` (0600, cluster-admin) with `server: https://192.168.150.11:6443`. That address is in the API server certificate. The mgmt network is reachable only from the hypervisor (NAT), so the API is not exposed beyond it. To reach it from elsewhere, use an SSH tunnel through the host:

```bash
ssh -N -L 6443:192.168.150.11:6443 youruser@your-kvm-host &
sed -i 's#server: .*#server: https://127.0.0.1:6443#' kubeconfig   # 127.0.0.1 is not in the SANs:
kubectl --tls-server-name k8s-api.lab.internal get nodes            # so pin the server name
```

## 11. Tear down

```bash
make destroy        # VMs, disks, seeds, both libvirt networks; keeps the base image and .pki/
```
