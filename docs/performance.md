# Performance profile

The defaults (4 vCPU, 8 GiB per VM, no pinning) suit a functional lab. For latency-sensitive workloads, such as a RAN function on the "edge" worker or a user-plane function on the "core" worker, use the per-VM options below. They are all optional and live in `inventory/host_vars/<vm>.yml`. A complete example for a 2-socket, 40-core host is in `inventory/examples/performance-numa.yml`.

## 1. Inventory the host

```bash
lscpu -e=CPU,NODE,SOCKET,CORE,ONLINE      # which CPUs are siblings, which NUMA node
numactl --hardware                        # memory per node
cat /sys/class/net/<nic>/device/numa_node # NIC locality (for SR-IOV later)
grep -i huge /proc/meminfo
```

Rules of thumb:

- Pin whole physical cores (both hyper-threads), never half a core shared with another VM.
- Keep each VM's vCPUs and memory on one NUMA node (`vm_numa_node`, strict), and on the same node as any NIC it will use.
- Leave the first core or two of each socket to the host (`vm_emulator_cpuset` puts the QEMU emulator threads there).

## 2. Per-VM options

| Variable | Effect (virt-install) |
|---|---|
| `vm_cpuset: [4, 44, 6, 46]` | `--cputune vcpupinN.vcpu=N,vcpupinN.cpuset=<cpu>`: vCPU N on host CPU `vm_cpuset[N]`. The length must equal `vm_vcpus` (preflight checks this). |
| `vm_numa_node: 0` | `--numatune 0,mode=strict`: guest memory only from that node |
| `vm_emulator_cpuset: "0-3,40-43"` | `virsh emulatorpin --config --live` after creation |
| `vm_hugepages_1g: true` | `--memorybacking hugepages.page0.size=1,hugepages.page0.unit=G`: the whole guest RAM in 1 GiB pages |

These apply when a VM is **created**. For an existing VM use `make rebuild-vm VM=<worker>`, or apply them with `virsh edit`.

## 3. Host kernel command line

Isolate the CPUs given to latency-sensitive VMs and reserve 1 GiB pages per NUMA node. This step needs a reboot and is not automated, deliberately. Example for the edge worker on node 0 with 16 vCPUs:

```bash
# /etc/default/grub.d/90-k8slab.cfg
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT intel_iommu=on iommu=pt \
  hugepagesz=1G hugepages=0:32,1:0 \
  isolcpus=managed_irq,domain,4-18:1/2,44-58:1/2 nohz_full=4-18:1/2,44-58:1/2 rcu_nocbs=4-18:1/2,44-58:1/2"
sudo update-grub && sudo reboot
```

- `4-18:1/2` is kernel cpulist stride syntax: use 1 CPU out of every 2, i.e. 4,6,8,...,18 (the even CPUs of node 0 in this example).
- `hugepages=0:32,1:0` reserves 32 × 1 GiB on node 0 only. This per-node syntax is supported by Ubuntu 24.04's 6.8 kernel.
- If the host already reserves 2 MiB pages with a `default_hugepagesz=2M` line, **do not add a second `default_hugepagesz`**: the kernel honours only the first, and the 1 GiB pool would then be empty. Add only `hugepagesz=1G hugepages=...` and request 1 GiB pages explicitly (which `vm_hugepages_1g` does).
- Ban IRQs from the isolated CPUs (`IRQBALANCE_BANNED_CPULIST` in `/etc/default/irqbalance`) and keep systemd off them (`CPUAffinity=0-3 40-43` in `/etc/systemd/system.conf`).

## 4. Inside the latency-sensitive worker

Give the kubelet a static CPU manager so Guaranteed pods get exclusive vCPUs. Add to the worker before joining, or patch `/var/lib/kubelet/config.yaml` and restart the kubelet:

```yaml
cpuManagerPolicy: static
reservedSystemCPUs: "0-1"
topologyManagerPolicy: single-numa-node
```

## 5. IPsec throughput

- **AES-NI** is used automatically by the kernel's `rfc4106(gcm(aes))` implementation. Check: `grep -m1 -o aes /proc/cpuinfo`, and use `--cpu host-passthrough` (the default here) so the guest sees it.
- **MTU** is the biggest lever. The cluster network is a host bridge, so it can run at 9000. Set `lab_networks.cluster.mtu: 9000`, `calico_mtu: 8900` and `workload_mtu: 8900` **before** building (or rebuild the networks and VMs). ESP overhead per packet then becomes negligible.
- **CPU per tunnel:** a single SA tends to be processed on one CPU per direction. For multi-gigabit flows between two nodes, split the traffic across several CHILD_SAs with different selectors. Per-CPU SAs (RFC 9611) need a newer strongSwan (6.1+) and kernel (6.13+) than Ubuntu 24.04 ships.
- **Replay window:** keep `ipsec_replay_window` at 1024 or higher on multi-queue virtio NICs. Out-of-order packets beyond the window are dropped and counted in `XfrmInStateSeqError`.
- **Measure** with `iperf3` between pods on different workers, and look at `mpstat -P ALL 1` on both VMs: one core at 100 % in softirq means you have reached the single-SA limit.
