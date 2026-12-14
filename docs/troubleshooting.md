# Troubleshooting

Start with the node-local proof script. It tells you which layer is wrong:

```bash
sudo /usr/local/sbin/k8slab-verify-ipsec -i cluster0 $(sudo swanctl --list-conns | awk '/^  [a-z0-9-]+: (TRANSPORT|TUNNEL)/{sub(":","",$1); print $1}')
```

## Quick reference

| Look at | Command |
|---|---|
| IKE/CHILD SAs | `sudo swanctl --list-sas` |
| Loaded connections | `sudo swanctl --list-conns` |
| Trap policies | `sudo swanctl --list-pols` |
| Kernel policies and SAs | `sudo ip xfrm policy`, `sudo ip -s xfrm state` |
| Kernel IPsec error counters | `cat /proc/net/xfrm_stat` |
| charon log | `journalctl -u strongswan -f`, or `sudo swanctl --log` |
| Guard drops | `sudo nft list table inet ipsec_guard` (look at the counters) |
| What is on the wire | `sudo tcpdump -ni cluster0 -Q out 'not esp and not udp port 500'` (must be empty) |

## Symptoms

### The IKE_SA does not establish

| Log line (`journalctl -u strongswan`) | Cause | Fix |
|---|---|---|
| `no IKE config found for A...B, sending NO_PROPOSAL_CHOSEN` | The peer had not loaded its configuration yet (boot race), or `local_addrs`/`remote_addrs` do not match the real addresses | Re-run `make ipsec` (its bring-up step re-initiates). Check `ip -br addr show cluster0` on both nodes. |
| `received AUTHENTICATION_FAILED notify` / `constraint check failed` | Wrong CA on one side, certificate for another name, or an expired certificate | `sudo swanctl --list-certs` on both ends. `make ipsec` re-issues anything within 30 days of expiry. Check the clock (`timedatectl`). |
| `no trusted ECDSA public key found for 'k8s-wX.ipsec.lab.internal'` | The peer's certificate does not chain to `k8slab-ipsec-ca.pem` (for example after a CA rotation on one side only) | Re-run `make ipsec` on all nodes |
| `PPK required but no PPK found` | PPK is enabled on one end only, or the IDs or secrets differ | Same `ipsec_ppk_secrets` everywhere. Run `make ipsec` on all nodes. |
| Retransmits, then `giving up after 5 retransmits` | IKE packets dropped on the path | `sudo nft list table inet ipsec_guard` on the peer (the IKE rule must count). Check that `cluster0` is up on both ends. |

### The IKE_SA is up, but a CHILD_SA is missing

- `TS_UNACCEPTABLE`: selectors differ between the ends. This usually means a hand-edited file or a half-applied change. Re-render with `make ipsec` and terminate the IKE_SA on the initiator.
- `unable to install inbound and outbound IPsec SA (SAD) in kernel` with `Requested type not found`: the kernel lacks ESP or AES-GCM. Check `sudo modprobe esp4` and `grep rfc4106 /proc/crypto`. Ubuntu's generic and virtual kernels have both; minimal or custom kernels may not.

### SAs are installed, but traffic between nodes fails

1. **Is it being dropped by the guard?** Compare the counters before and after a ping. `clear text would leave` incrementing means a flow leaves without matching any SA. Typical causes:
   - Calico was switched to `VXLANCrossSubnet` or BGP/native routing: pod IPs go on the wire unencapsulated and match no selector. Use `encapsulation: VXLAN`.
   - Calico autodetected the wrong interface (`mgmt0` or `wl0`). The `Installation` pins `nodeAddressAutodetectionV4.interface: cluster0`. Check `kubectl get nodes -o wide` (INTERNAL-IP must be 10.250.10.x).
   - A workload uses an address outside its node's workload /24.
2. **Is it MTU?** Small pings work but TCP stalls: check `ip link show vxlan.calico` (expect 1400) and that `calico_mtu` is set. Test with `ping -M do -s 1372 <pod IP>`.
3. **Anti-replay drops?** `XfrmInStateSeqError` growing in `/proc/net/xfrm_stat` means the replay window is too small for the reordering; raise `ipsec_replay_window`.

### Nodes go NotReady after a strongSwan restart or a reboot

Expected for a few seconds. With a clean stop, charon removes its kernel policies and the guard blocks the node until the initiators re-establish. If it persists:

```bash
sudo systemctl status ipsec-guard strongswan
sudo swanctl --list-sas
sudo swanctl --initiate --child <tunnel>-node   # on the initiator of that tunnel
```

### Everything opened up or broke after someone ran `systemctl restart nftables`

Ubuntu's `/etc/nftables.conf` starts with `flush ruleset`, which removes the guard **and** Calico's and kube-proxy's tables. Restore them:

```bash
sudo systemctl reload ipsec-guard
sudo systemctl restart kubelet     # kube-proxy and calico-node re-sync their rules
```

Prevent it with `sudo systemctl mask nftables` if nothing else on the node uses that service.

### tcpdump shows clear-text packets on `cluster0`

Check the direction. Inbound ESP is decrypted and **re-injected on the same interface**, so `tcpdump -ni cluster0` shows the inner packets as well. That is normal. Only **egress** matters: `tcpdump -Q out`. A packet seen with `-Q out` that is not ESP or IKE is a real leak. Capture it, open an issue, and check the guard's `postrouting` counter (it should have dropped the packet before it reached the wire; tcpdump's egress tap runs after netfilter).

### `kubeadm join` hangs on "waiting for the kubelet to perform the TLS Bootstrap"

The worker cannot reach `k8s-api.lab.internal:6443`:

```bash
getent hosts k8s-api.lab.internal               # -> 10.250.10.11
sudo swanctl --list-sas | grep -A6 'cp1-wX'     # node CHILD_SA installed?
curl -k https://k8s-api.lab.internal:6443/readyz
```

### `virt-install` fails

- `ERROR    Unknown OS name 'ubuntu24.04'`: the host's osinfo-db is older than the guest OS. Set `vm_osinfo: linux2022` (or `--osinfo detect=on,require=off`) or update `osinfo-db`.
- `Unable to find hugepages` / `unable to map backing store`: 1 GiB pages are not reserved on that NUMA node (`grep -i huge /proc/meminfo`, `/sys/devices/system/node/node*/hugepages/`). See `docs/performance.md`.
- `cannot set CPU affinity`: `vm_cpuset` lists CPUs that do not exist or are offline (`lscpu -e`).

### Multus pods stuck in `ContainerCreating`

`kubectl describe pod` shows the CNI error.

- `failed to find plugin "static"`: the `kubernetes-cni` package provides `/opt/cni/bin/static`. Check the node.
- `error adding container to network "wl-k8s-w1": ... bridge wl0 ...`: the pod is not on the node that the attachment belongs to. Use `nodeName` or `nodeSelector` that matches the `wl-<node>` name.
- Multus daemon restarts with OOMKilled: raise `k8s_addons_multus_memory`.
