# Security policy

## Reporting a vulnerability

Please do **not** open a public issue for a security problem. Use GitHub's private vulnerability reporting ("Security" tab → "Report a vulnerability") and include:

- what you found and its impact (for example, clear text on `cluster0`, an authentication bypass, a key exposure);
- the commit, the inventory variant (mesh, hub-transit or PPK) and the kernel and strongSwan versions;
- reproduction steps, ideally as a change to `tests/netns-ipsec-test.sh`.

You should get an acknowledgement within a few working days.

## Scope

In scope: anything that lets traffic between the VMs leave unencrypted, lets an unauthenticated host reach a node over the cluster network, weakens the negotiated cryptography, or exposes key material through the automation (logs, file modes, the repository).

Out of scope: compromise of the hypervisor itself (it can read guest memory), and vulnerabilities in upstream components (report those to strongSwan, Kubernetes, Calico, containerd or Ubuntu).

## Handling secrets in this repository

- `.pki/` (the lab CA and issued certificates) and `kubeconfig` are git-ignored. Keep them that way.
- Put `ipsec_ppk_secrets` and any other secret in an Ansible Vault file (`inventory/group_vars/all/vault.yml`, also git-ignored by default).
- `tests/ppk-test-vars.yml` contains **public test keys**. They exist only for CI and must never be used for a real deployment.
