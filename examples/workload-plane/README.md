# Workload plane example

Pods that need **fixed, routable addresses** (for example a RAN function and a core function that peer by IP) attach a second interface, `net1`, to the node's `wl0` bridge through Multus. Each node owns one /24 and has its own NetworkAttachmentDefinition:

| Node | NAD | Subnet | Gateway (`wl0`) |
|---|---|---|---|
| k8s-cp1 | `workload-plane/wl-k8s-cp1` | 10.251.1.0/24 | 10.251.1.1 |
| k8s-w1 | `workload-plane/wl-k8s-w1` | 10.251.2.0/24 | 10.251.2.1 |
| k8s-w2 | `workload-plane/wl-k8s-w2` | 10.251.3.0/24 | 10.251.3.1 |

```bash
kubectl apply -f examples/workload-plane/pods.yaml
kubectl -n workload-plane wait --for=condition=Ready pod --all
kubectl -n workload-plane exec wl-client -- ping -c3 -I net1 10.251.3.20
kubectl -n workload-plane exec wl-client -- iperf3 -c 10.251.3.20 -t 10
```

On k8s-w1, `sudo swanctl --list-sas` shows the bytes of `w1-w2-wl` increasing, and `sudo tcpdump -ni cluster0 -Q out host 10.251.3.20` stays silent: the workload addresses only exist inside ESP.

Rules:

- Schedule the pod on the node whose NAD it uses (`nodeName` or a `nodeSelector` on `kubernetes.io/hostname`).
- Pick addresses from that node's /24 and avoid `.1` (gateway) and `.250` (used by `make verify`).
- Kubernetes Services do not cover `net1`. Peers address each other directly, which is the point of fixed addresses.
- NetworkPolicy (Calico) applies to the pod's primary interface, not to `net1`. On the workload plane, filtering belongs in the node's nftables (the guard already enforces "only via IPsec").
