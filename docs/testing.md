# Testing

Three levels, from seconds to a full build.

## 1. Static (no root, no VMs): `make lint`

- `yamllint -s .` (strict)
- `ansible-lint -p` (production profile)
- `shellcheck -x scripts/*.sh tests/*.sh`
- `ansible-playbook --syntax-check` on every playbook
- `make preflight`: inventory invariants (unique addresses, a complete mesh, valid names, PPK key length, pin-list lengths)

## 2. IPsec in network namespaces (root, no VMs): `make test-ipsec`

`make render` runs `playbooks/render.yml` with `render_only: true`. The `node_network`, `ipsec_guard`, `ipsec_pki` and `strongswan` roles write into `build/<node>/` instead of `/`, including **real keys and certificates** from the lab CA. The render is idempotent: a second run reports `changed=0`.

`tests/netns-ipsec-test.sh build` then builds:

```
[<node>-pod] --veth-- wl0 [<node>] cluster0 --veth-- br0 [ipsec-lan] -- [attacker]
```

for every node, and runs one `charon-systemd` per node namespace. The rendered `/etc/swanctl` and `strongswan.d` are bind-mounted by `ip netns exec`; the only addition is a test file that sets a per-namespace vici socket and a log file. The rendered `guard.nft` is loaded (twice, to prove idempotence), and the routes are read from the rendered netplan file.

| # | Check | Needs kernel ESP |
|---|---|---|
| 1 | Guards validate and load. Configs load with no warnings. Every IKE_SA is ESTABLISHED with the intended suite (and `/PPK` in the PPK variant). Every CHILD_SA is negotiated with exact selector matches and then INSTALLED. Trap policies exist for every CHILD_SA. | Install step only |
| 2 | Node-to-node and pod-to-pod ping across every ordered pair (pods use two addresses so that /25 split selectors are exercised), plus a 2 MB TCP transfer | Yes |
| 3 | A sniffer on the shared bridge sees ESP and IKE only | No (on a kernel without ESP it verifies that nothing leaks while every flow is held back) |
| 4 | Every CHILD_SA has non-zero bytes in **and** out | Yes |
| 5 | A LAN host without keys cannot reach any node; the guard's input counter rises | No |
| 6 | Guard deleted, charon running: the trap policies alone leak nothing | No |
| 7 | charon killed: its policies are flushed, the guard alone blocks node and pod traffic, nothing leaks, and the postrouting and forward counters rise | No |
| – | `scripts/verify-ipsec.sh` against a live namespace | – |

Variants:

```bash
make test-ipsec-all       # mesh, hub-transit (inventory/examples/hub-transit.yml), PPK (tests/ppk-test-vars.yml)
```

**Kernel ESP.** Some sandboxes and container kernels are built without `CONFIG_INET_ESP`. The harness probes for it (`ip xfrm state add ... rfc4106(gcm(aes))`). Without it, the data-plane checks (2 and 4) are reported as **SKIP** and check 1 asserts that the only CHILD_SA failure is the kernel SAD install, never a proposal, selector or authentication error. CI sets `REQUIRE_ESP=1`, which turns a missing ESP into a failure instead of a skip, so a green CI run means every check really ran.

## 3. Full build: `make all`

Builds the real VMs and finishes with `make verify` (see the runbook, stage 6). Run it after any change to the hypervisor, cloud-init or Kubernetes roles, and after bumping `versions.yml`. A clean second run of `make all` (no `changed` tasks except the verification pods) is the idempotence check.

## CI

`.github/workflows/ci.yml` runs on every push and pull request:

1. **lint**: yamllint, ansible-lint, shellcheck, syntax check, preflight (normal, hub-transit and PPK inventories).
2. **ipsec-netns**: installs strongSwan, nftables and tcpdump on `ubuntu-24.04`, then runs `make test-ipsec-all` with sudo.

The full VM build needs nested virtualisation and about 26 GiB of RAM, so it is not part of hosted CI. Run it on a self-hosted runner if you want it gated.
