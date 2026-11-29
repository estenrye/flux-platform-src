# 32. step-ca on core-infra as the identity CA for agents

Date: 2026-11-19

## Status

Proposed

## Context

Scotty (the lab-manager agent) and later agents will read secrets from OpenBao with TLS client certificates,
and the lab will move to SSH certificates. `pcd-lab-manager`'s OpenBao consumption spec (§20) asks core-infra for
a CA, `ca.rye.ninja`, that issues those identities. The controlplane's step-ca died with the cluster
(`docs/memory/controlplane-decommission.md`); the old root `6cdc50de…` is retired. Constraints:

- Keys of the CA must not be on the cluster, in git or in OpenBao, and the CA must work with OpenBao down (CA-R6).
- A first certificate for an agent must need a human with MFA; renewal must be automatic.
- X.509 name constraints cannot bind a SPIFFE URI's path (verified 2026-11-19), and step-ca's SSH `policy` blocks
  did not restrict principals in the offline test.
- Barbican on PCD is Simple Crypto, one replica, and an access-ruled application credential can read exactly
  one payload (`docs/memory/pcd-barbican-access-rules.md`).

## Decision

- Run step-ca (chart 1.30.1, step-ca 0.30.2) as `applications/step-ca` with `applications/step-ca-db` (CNPG 3,
  barman to SeaweedFS). One replica; HA is the database plus restart.
- **Two roots** (ECDSA P-256, ~10 y), each generated on its own Nitrokey 3A Mini (PIV, slot 9C), offline, never
  exportable: **root A** signs the intermediate; **root B** is a standby that signs nothing until A is lost. Both
  certificates are in the trust bundle from day one. See the amendment below. **Online intermediate** (1 y,
  `maxPathLen: 0`) and the **SSH user/host CA keys** in Barbican, fetched at pod start by an init container into
  memory, using an application credential limited to those payloads.
- **One OIDC provisioner per agent** (Keycloak `ryezone-labs`, client `step-ca`, group `ACL_StepCA_Admin`), whose
  x509 **template** enforces the identity (one URI SAN under the agent's path, CN, `clientAuth` only); SSH rules
  likewise in templates; X5C `agent-<name>-ssh` for automation SSH user certs; `human-esten` for esten's SSH.
- 30-day leaves, renewal on, renewal after expiry off, CRL on revoke.
- Not wired into `clusters/core-infra` until the ceremony and Barbican steps are done (fail closed meanwhile).

## Consequences

- A new agent or consumer means a template edit and a new provisioner, reviewed in this repo; agents cannot widen
  their own identity.
- The intermediate key is exported to the pod at run time and protected by Barbican's single KEK: acceptable for
  a 1-year intermediate under an offline hardware-token root, revocable by re-issue; upgrade path is NetHSM over
  PKCS#11.
- A restart during a Barbican outage leaves the CA down until it returns; running pods and client renewals
  are unaffected. OpenBao logins never call step-ca.
- Revocation does not reach OpenBao's cert auth (CRLs are not loaded there); expiry (30 d) and disabling the
  OpenBao cert role are the backstops.
- Verified offline: templates, claims, renewal, SSH principals (`tests/step-ca/test-provisioner-templates.sh`).
  Unverified until live: OIDC provisioner against in-cluster Keycloak, TLS passthrough on `external-dedicated`,
  NAT64 egress to `pcd.rye.ninja`.

## Amendment 2026-11-28: two roots on Nitrokey 3A Minis, not one root on a Nitrokey HSM 2

The plan was one root in a Nitrokey HSM 2 with a DKEK 2-of-3 backup restored to a spare (spec OB-D20, V24). It
did not survive the hardware:

- The HSM 2 on hand was already initialized (token `lab-hsm`, two RSA-2048 keys) and its SO-PIN could not be
  recovered, so it cannot be wiped. It is left as it is and is not part of this CA.
- The Nitrokey 3A Mini (firmware 1.9.1) PIV applet generates P-256 keys on the device but cannot export them, so
  there is no DKEK-style backup. Its key import (`nitropy nk3 piv --experimental import-key`) accepts only an
  RSA-2048 key and certificate in a PKCS#12 file, so a P-256 root cannot be generated off-token and copied to
  several tokens. An RSA-2048 root would run to 2036, past the 2030 NIST disallow date, and would change CA-R1.

Decision: **two independent P-256 roots**, A and B, each generated on its own token. A signs the intermediate.
B is trusted by every consumer from day one but signs nothing until A is lost; then B signs a new intermediate
and nothing needs re-pinning.

Consequences:

- The backup the DKEK gave is replaced by a second trust anchor. Losing token A is a rollover (B signs a new
  intermediate, 30 days' notice per CA-R8 where time allows), not a re-bootstrap.
- Compromise of either token compromises the whole system, since both roots are trusted. Keep them apart.
- Spec §20 assumes one root fingerprint. Scotty's side must accept a two-certificate trust bundle (OpenBao cert
  roles included). **Open until Scotty agrees.**
- Two ceremonies, two fingerprints each to record, never mixed with the intermediate's.
- The `nitropy` PIV commands and the PKCS#11 signing path are unverified until run on the real tokens.
