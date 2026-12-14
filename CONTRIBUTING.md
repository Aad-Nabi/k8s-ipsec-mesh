# Contributing

1. Open an issue describing the change, especially anything that touches selectors, the guard or the PKI.
2. Keep changes idempotent: a second run of the affected playbook must report `changed=0`.
3. Before opening a pull request:

   ```bash
   make lint
   make test-ipsec-all        # sudo; renders and tests mesh, hub-transit and PPK
   ```

   If you touched the hypervisor, cloud-init or Kubernetes roles, also run `make all` on a real host and paste the `make verify` summary into the PR.
4. Version bumps (`inventory/group_vars/all/versions.yml`) go in their own PR, one component at a time, with the upstream release notes linked.
5. Record design changes as a new ADR in `docs/adr/` (copy the format of an existing one).

Commit messages: imperative mood, with the scope first, for example `strongswan: raise replay window to 1024`.
