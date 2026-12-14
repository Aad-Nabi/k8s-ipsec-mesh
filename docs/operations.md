# Operations (day 2)

## Certificates

| Task | Command | Effect |
|---|---|---|
| Automatic renewal | `make ipsec` | Any node certificate with less than 30 days left (`ipsec_cert_renew_before`) is re-issued and credentials are reloaded. Existing SAs continue. |
| Rotate now | `make rotate-certs` | Re-issues every node certificate (same node keys), one node at a time |
| Rotate and re-authenticate now | `make rotate-certs EXTRA="-e ipsec_rotate_reauth=true"` | Each initiator tears down and re-initiates its IKE_SAs with the new certificates. Expect a sub-second gap per tunnel; packets are held by the trap policies, never sent in clear text. |
| New node key | `ssh <node> sudo rm /etc/swanctl/private/<node>.key && make ipsec` | New key, new CSR, new certificate |
| Rotate the CA | Move `.pki/` aside, run `make ipsec` (all nodes get the new CA and certificates in parallel), then `make rotate-certs EXTRA="-e ipsec_rotate_reauth=true"` | Existing SAs keep running until re-authentication. A node that re-authenticates before its peer has the new CA fails briefly. Do it in a maintenance window. |

Check expiry:

```bash
for n in k8s-cp1 k8s-w1 k8s-w2; do
  openssl x509 -in .pki/issued/$n.pem -noout -subject -enddate
done
ssh ops@192.168.150.12 sudo swanctl --list-certs | grep -E 'subject|validity'
```

Back up `.pki/ca.key` offline. Whoever holds it can mint identities for the mesh.

## Rekeying and SA health

strongSwan rekeys CHILD_SAs every hour and IKE_SAs every 4 hours, with random jitter. The new SA is installed before the old one is deleted, so rekeying does not interrupt traffic. To force it:

```bash
sudo swanctl --rekey --child w1-w2-node
sudo swanctl --rekey --ike w1-w2 --reauth
```

Watch it live:

```bash
sudo swanctl --log            # stream charon logs over vici
sudo swanctl --monitor-sa     # SA up/down/rekey events
sudo ip -s xfrm state         # per-SA byte, packet and replay-error counters
cat /proc/net/xfrm_stat       # XfrmInNoStates, XfrmInStateSeqError (replay), XfrmOutPolBlock
```

## Changing the IPsec configuration

1. Edit `inventory/group_vars/all/ipsec.yml` (or a host or extra-vars file).
2. `make render test-ipsec`: inspect `build/<node>/etc/swanctl/conf.d/k8slab.conf` and run the namespace test.
3. `make ipsec`: renders the configuration and runs `swanctl --load-all`. **Changed connections apply only to new SAs.** To apply them now, on each initiator run `sudo swanctl --terminate --ike <tunnel>`. The bring-up step, or the next `make ipsec`, re-initiates.

## Upgrading Kubernetes

The packages are held, so upgrades are deliberate. For one minor version at a time (for example 1.37 → 1.38):

```bash
# Control plane
ssh ops@192.168.150.11
sudo sed -i 's#/v1.37/#/v1.38/#' /etc/apt/sources.list.d/kubernetes.sources
sudo apt-get update
sudo apt-mark unhold kubeadm && sudo apt-get install -y kubeadm=1.38.X-1.1 && sudo apt-mark hold kubeadm
sudo kubeadm upgrade plan && sudo kubeadm upgrade apply v1.38.X
kubectl drain k8s-cp1 --ignore-daemonsets
sudo apt-mark unhold kubelet kubectl
sudo apt-get install -y kubelet=1.38.X-1.1 kubectl=1.38.X-1.1 && sudo apt-mark hold kubelet kubectl
sudo systemctl restart kubelet && kubectl uncordon k8s-cp1

# Each worker in turn: the same repository and package steps, then
sudo kubeadm upgrade node        # on the worker
kubectl drain k8s-w1 --ignore-daemonsets --delete-emptydir-data   # from the control plane
# upgrade kubelet/kubectl, restart kubelet, then: kubectl uncordon k8s-w1
```

Finally set `kubernetes_version` in `inventory/group_vars/all/versions.yml` to the new release and commit it, so a rebuild produces the same cluster. IPsec is untouched by a Kubernetes upgrade. Rebooting the control-plane VM interrupts only the tunnels that terminate on it (and, in the hub-transit variant, the transit prefixes).

**Calico:** bump `calico_version` and re-run `make kubernetes`. The role re-applies the operator manifests server-side when they change, and the operator rolls Calico.

## Upgrading strongSwan

strongSwan comes from Ubuntu's archive, so security updates arrive through `apt`. Restarting `strongswan.service` tears the SAs down; the initiators re-establish within seconds and the trap policies plus the guard keep the gap closed. Upgrade one node at a time:

```bash
ansible k8s_cluster -b -f 1 -m ansible.builtin.apt -a "name=charon-systemd,strongswan-swanctl,libstrongswan-standard-plugins state=latest update_cache=true"
make verify
```

## Rebuilding a worker VM

```bash
make rebuild-vm VM=k8s-w2
```

This drains the node and deletes the Node object, makes the peers drop their SAs to it, destroys and undefines the VM and deletes its disk and seed, forgets its SSH host key, recreates it from the image, and runs the baseline, guard, PKI, strongSwan (on all nodes, so peers re-initiate), `kubeadm join` and labels. The control-plane VM is refused: rebuilding it means restoring etcd (see below).

## Backing up the control plane

```bash
ssh ops@192.168.150.11 'sudo ETCDCTL_API=3 etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save /var/backups/etcd-$(date +%F).db'
```

`etcdctl` is not installed by default. Copy it from the etcd image, or run the command with `crictl exec` in the etcd static pod. Store the snapshot together with `/etc/kubernetes/pki` **and** `.pki/` from the controller: the snapshot and the Kubernetes PKI restore the cluster, and `.pki/` restores the mesh. All three are secrets.

## Adding post-quantum PPKs to a running mesh

1. Put `ipsec_ppk_enabled: true` and the three secrets in an Ansible Vault file.
2. `make preflight` (it checks key presence and length).
3. `make ipsec`, then on each initiator `sudo swanctl --terminate --ike <tunnel>`. With `ppk_required = yes`, an IKE_SA can only come up once both ends have the key, so do it in a window.
4. `swanctl --list-sas` shows `.../PPK` on each IKE_SA.

## Scaling beyond three nodes

Add a host to `k8s_workers` with its own `host_vars` and append one tunnel per existing node to `ipsec_tunnels`. A full mesh grows as n(n−1)/2 tunnels (fine up to roughly a dozen nodes). `make preflight` refuses an incomplete mesh. Then run `make hypervisor nodes ipsec kubernetes addons verify`. Existing VMs and SAs are left alone, and the new node's peers load their new connections.
