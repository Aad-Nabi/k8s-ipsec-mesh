# ADR 0005: Private CA with node-generated keys

- Status: accepted
- Date: 2026-12

## Context

IKEv2 needs authentication. PSKs do not scale to a mesh and give no per-node identity. A public CA is inappropriate for internal identities.

## Decision

A dedicated ECDSA P-384 CA on the Ansible controller (`.pki/`, git-ignored). Each node generates its private key locally, and Ansible moves only the CSR and the certificate. Certificates last one year and are renewed automatically 30 days before expiry. Each connection pins `remote.id` and `remote.cacerts`. The CA carries no name constraints.

## Consequences

- Compromise of the controller's repository checkout does not reveal node keys. Compromise of `.pki/ca.key` lets an attacker mint identities, so keep it offline or move signing into Vault or step-ca (the `ipsec_pki` role isolates that step).
- No name constraints, because strongSwan 5.9.13 (Ubuntu 24.04) evaluates several permitted DNS constraints as AND (fixed in 5.9.14). Intermediates from an enterprise PKI must permit at most one domain.
- Revocation is "re-issue and re-authenticate" (`make rotate-certs`). With three identities and one-year lifetimes this is simpler and more reliable than CRL distribution.
