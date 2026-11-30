# step-ca (ca.rye.ninja)

The certificate authority for agents' client identities and the SSH CA, on core-infra:
`applications/step-ca-db` (CNPG, 3 instances) and `applications/step-ca` (one replica; the chart supports
no more). Requirements: `pcd-lab-manager/docs/superpowers/specs/2026-11-17-openbao-consumption-design.md`
§20 (CA-R1–R18, acceptance tests CA-AT1–AT10). ADR 0032. Status: `docs/memory/step-ca-core-infra.md`.

## What is built, and what is held

| Piece | State |
|---|---|
| `step-ca-db`, backups, SeaweedFS role `StepCaDbBarman`, bucket `step-ca-db-barman` | In `clusters/core-infra` |
| Keycloak clients `step-ca` (agent-scotty) and `step-ca-human` (human-esten), one per OIDC provisioner because step-ca keys an OIDC provisioner on issuer + client ID (both public, PKCE S256, loopback redirect) and group `ACL_StepCA_Admin` | In the realm config; re-run the config Job |
| `applications/step-ca` | **Not wired.** Fails closed (init container refuses placeholders) until the go-live steps below |
| Provisioners | `agent-scotty` (OIDC: X.509 client certs, SSH host certs), `agent-scotty-ssh` (X5C: SSH user certs `scotty`, `lab-apply`), `human-esten` (OIDC: SSH user cert `esten`) |

## Design points that are not obvious

- **Hierarchy (CA-R1, amended in ADR 0032):** two *new* offline roots (ECDSA P-256, ~10 y), **A** and **B**, each
  generated on its own Nitrokey 3A Mini (PIV slot 9C, non-exportable), never on a cluster. A signs this pod's
  online intermediate (1 y, `maxPathLen: 0`); B is a trusted standby that signs nothing until A is lost. There is
  no key backup: B is the backup. The old controlplane root `6cdc50de…` is retired. The Nitrokey HSM 2 (`lab-hsm`)
  is not used here; it holds unrelated keys and its SO-PIN is lost.
- **Keys (CA-R18):** the intermediate and the two SSH CA keys live in Barbican on `pcd.rye.ninja`. The
  `fetch-keys` init container exchanges a Keystone application credential (access rules: `GET` on exactly those
  payloads) for a token, then reads each payload into a memory-backed `emptyDir`. Barbican is Simple Crypto
  with a single replica ([[pcd-barbican-access-rules]]), so the script retries ~5 minutes, then the pod fails.
- **Independence (CA-R6):** nothing here reads from or writes to OpenBao; the database's TLS is a private
  cert-manager CA, not step-ca; step-ca's own server certificate is issued by itself.
- **Identity rule is in the template, not name policy.** X.509 name constraints match a URI's host only, so
  `spiffe://agents.rye.ninja/<agent>/*` cannot be a policy. The `agent-scotty` x509 template requires exactly
  one URI SAN `spiffe://agents.rye.ninja/scotty/(applier|runtime)`, CN `scotty-<consumer>`, no DNS/IP/email SAN,
  `clientAuth` only. **A new agent or consumer is a template edit** (a new provisioner `agent-<name>`).
  `tests/step-ca/test-provisioner-templates.sh` runs a real local step-ca 0.30.2 on the config in `values.yaml`.
- **Lifetimes (CA-R4):** 720 h default and max, min 5 m, renewal on, renewal after expiry off.
- **CRL (CA-R5):** `generateOnRevoke`, served on `http://ca.rye.ninja/1.0/crl`. OpenBao's cert auth does not
  read it (plan V26), so a revoked leaf still logs in to OpenBao until it expires; the kill switch there is
  disabling the cert role.
- **Clients' `groups` claim:** the OIDC provisioners admit only `ACL_StepCA_Admin`; MFA is Keycloak's.
  `step` must listen on the redirect Keycloak allows: `--listen 127.0.0.1:10000`.

## Go-live (human steps, in order)

1. **Rollout prerequisites (PR 1, done 2026-11-29):**
   - SeaweedFS IAM: `seaweedfs-iam-config` is CreatedOnce, so the merged template does not reach the live Secret.
     Check it (`kubectl -n seaweedfs get secret seaweedfs-iam-config -o jsonpath='{.data.iam\.json}' | base64 -d | grep -c StepCaDb`;
     `0` means the barman sidecar gets `AccessDenied` from STS). Roll it out the way the header of
     `eso.external-secret.iam-config.yaml` says: delete the Secret, let ESO recreate it, then
     `kubectl -n seaweedfs rollout restart sts/seaweedfs-filer` (the filers read it only at start; about 1.5 minutes).
     **This rotates the STS signing key** (it comes from an ESO Password generator, so any re-render draws a new
     one, patch route included). Effect on 2026-11-29: none visible; all seven databases kept archiving. Baseline
     `ContinuousArchiving` on every `clusters.postgresql.cnpg.io` before and check it after.
   - The `seaweedfs-bucket-hook` Job can fail once with `raft.Server: Not current leader` (the hook reaches the masters
     through their Service). The masters were healthy; deleting the Job and `flux reconcile kustomization flux-platform
     -n flux-system --with-source` re-ran it cleanly. Confirm bucket `step-ca-db-barman` exists.
   - Take a manual `Backup` and check `ContinuousArchiving` is `True` (done: `step-ca-db-manual-20261129`).
   - Re-run the Keycloak config Job (creates clients `step-ca` and `step-ca-human`, group `ACL_StepCA_Admin`, and esten's membership):
     a Flux reconcile recreates `keycloak-config-cli` when it is missing (it has a 600 s TTL). Verify the client and
     the group in the Keycloak admin UI; the Job log does not name resources.
2. **Restore drill (CA-AT8, CA-R12).** Same pattern as the Harbor drill (`docs/runbooks/harbor.md`). Manifest:
   `tests/step-ca/restore-drill.cluster.yaml` (scratch Cluster `step-ca-db-drill`, one instance, no WAL archiving,
   not in any kustomization). Two rounds, because CA-AT8 expects issued certificates and revocations to be present
   and `step-ca-db` is empty until the CA runs:
   - **Round 1, mechanics (any time after the database archives; needs no running CA).**
     1. The recovery pod authenticates as its own ServiceAccount, `step-ca:step-ca-db-drill`, which is a second
        trust statement on `StepCaDbBarman` (added with the go-live PR, and kept: it exists only while a drill runs,
        and the drill cluster never archives). Merging the IAM change needs the Secret roll above (delete, filer restart).
     2. Marker in the live database **after** the last base backup, so WAL replay is proven:
        `kubectl -n step-ca exec step-ca-db-1 -c postgres -- psql -d stepcas -c "create table drill_marker as select now() as at, 'round1' as note; select pg_switch_wal();"`
        then wait until `kubectl -n step-ca get cluster step-ca-db` shows archiving `True` and a new segment in the
        sidecar log (`Archived WAL file`).
     3. `kubectl apply -f tests/step-ca/restore-drill.cluster.yaml`; wait for `Cluster in healthy state` (Harbor took
        about 3.5 minutes).
     4. Compare: `kubectl -n step-ca exec step-ca-db-drill-1 -c postgres -- psql -d stepcas -c "select * from drill_marker; \dt"`
        must show the marker row, and the table list must equal the live one.
     5. Tear down: `kubectl -n step-ca delete cluster step-ca-db-drill` (the `-delete` volume goes with it), then
        `drop table drill_marker` in the live database. Record the time, the size and the result below.
   - **Round 2, CA-AT8 proper (after acceptance, with real data).** Issue a few certificates with `agent-test`, revoke
     one, wait for the next WAL archive, then repeat steps 3-5 and check the issued and revoked certificates are
     present in the scratch database (`select count(*)` on the step-ca tables, live against drill). Revocations
     after the restore point are re-applied from the revocation log (CA-R12). This round gates handing the CA to
     Scotty (spec §20: CA-AT1-AT8 and AT10 pass before OpenBao consumption).
3. **Root ceremony (esten, physical, offline; done 2026-11-28/29, the commands below worked as written):** two
   Nitrokey 3A Minis (firmware 1.9.1), one per root, one at a time on an offline Rocky live ISO with `opensc`,
   `pynitrokey[pcsc]` (`nitropy`) and `step-kms-plugin` installed beforehand (a reboot loses them; stage the
   packages and wheels on a USB stick). Never plug in both tokens at once.
   1. **Per token, before any key:** change the PIV admin key (factory default is documented, 3DES; use AES-256),
      the PIN (default `123456`, 6-8 digits) and the PUK (default `12345678`):
      `nitropy nk3 piv --experimental change-admin-key`, `change-pin`, `change-puk`. Admin key, PIN and PUK go to
      1Password as separate items, **per token**. PIN and PUK each have 3 tries; an exhausted PUK means a
      factory reset (`factory-reset`), which deletes all keys.
   2. **Generate root A** on token A: `nitropy nk3 piv --experimental generate-key --key 9c --algo nistp256
      --subject-name "CN=<root A name>" --path rootA.csr`. The key is generated on the device and cannot be
      exported. Then self-sign root A through PKCS#11 (OpenSC PIV module `opensc-pkcs11.so`; `step-kms-plugin` or
      `openssl req -x509` with the pkcs11 engine; ~10 y, `ca`, `cert sign`, `crl sign`), and write the
      certificate back (`nitropy nk3 piv --experimental write-certificate --key 9c`) so OpenSC exposes the key.
   3. **Generate root B** the same way on token B, a different subject name (`<root B name>`).
   4. **Prove each token signs** (sign a test file with the token PIN, verify with the public key) before
      leaving the ceremony. Token B is only needed again if A is lost: store it apart from A (home safe and
      off-site), and record where each is.
   5. Generate the intermediate key pair on a trusted workstation and sign its certificate with **root A**
      (1 y, `maxPathLen: 0`, `crl sign` and `cert sign`), and the two SSH CA keys (Ed25519). **Done 2026-11-29
      on the live ISO, in `/dev/shm`** (the Mac was not used): P-256 intermediate key and CSR, PKCS#8 Ed25519
      SSH keys (the OpenSSH `.pub` derived from the raw key bytes, `ssh-keygen -i -m PKCS8` cannot import
      Ed25519), signed with root A through PKCS#11 (`openssl x509 -req -CAkey pkcs11:...`). Only the CSR and
      the public files ever left the ISO; the private keys went straight to Barbican and were read back
      byte-identical.
   6. Record **root A, root B and intermediate fingerprints separately** (the 2026-07 root-vs-intermediate
      mix-up). Only the public certificates leave the live ISO (on a USB stick); no private key is ever on disk.
   7. **If token A is lost** (rollover): sign a new intermediate with root B (30 days' notice, CA-R8, where
      there is time); consumers already trust B, so nothing is re-pinned. Then make a new standby root C and
      add it to the bundle.
4. **Barbican (esten, on `pcd.rye.ninja`; `source /root/openstackrc`):**
   1. Create a dedicated tenant project (`step-ca`) and a non-admin user (`step-ca-admin`) holding `member` and
      `reader` there (do not use the `service` project: a credential made by its `admin` user inherits every role).
   2. Store the three keys from the ceremony host straight into Barbican over `curl` as that user (Keystone
      password token, `POST /barbican/v1/secrets`, base64 payload) and read each payload back to prove it is
      byte-identical before the ISO is rebooted. Note each UUID.
   3. As that user: `openstack application credential create step-ca --role member --access-rules '[{"service":"key-manager","method":"GET","path":"/v1/secrets/<uuid>/payload"}, ...]'`
      with one rule per secret. **`--role reader` is not enough:** Keystone passes the request but Barbican returns
      403 on the payload (2026-11-29); `member` works (PCD has no `creator` or `observer` role). The access rules,
      not the role, bound the credential. Verify like the V12 probe: the three payloads 200, the metadata of each
      secret and the list 401 (verified 2026-11-29).
   4. Store id and secret in 1Password (`core-infra` vault, item `step-ca-barbican-credential`, fields `username` (the application credential id) and
      `credential` (the secret)). Track a yearly rotation issue. **Never** store any of this in OpenBao.
5. **Fill the repo and wire the app (go-live PR):** `resources/pki.configmap.yaml` (root A, root B and intermediate PEMs, the two SSH CA
   public keys: done 2026-11-29), `resources/key-fetch.configmap.yaml` (the three UUIDs), `defaults.json` `fingerprint` (root A),
   `REPLACE_LAB_APPLY_SOURCE_ADDRESSES` if the lab SSH spec is ready (**still a placeholder**: until set, `lab-apply`
   SSH certs carry a `source-address` nothing matches, so they cannot log in); `applications/step-ca/base` is
   uncommented in `clusters/core-infra/kustomization.yaml` by the go-live PR.
6. **DNS and exposure:** `ca.rye.ninja` to `step-ca-gateway`'s address (external-dns / UniFi LAN record, as for
   Harbor). Verify the Gateway accepts a `TLSRoute` on `external-dedicated` (V4) and that the proxy reaches
   `step-certificates:9000` (post-DNAT port rules). UniFi zone rules for the gateway host and `fw-01`'s transit
   address are esten's (CA-R10).
7. **Acceptance:** CA-AT1–AT8 and AT10 (chainsaw suites under `tests/step-ca/`, still to write; AT9 is Scotty's),
   with the throwaway agent `agent-test`. Then post root and intermediate PEMs and fingerprints, and the SSH CA
   public keys, as a comment on the trust-material issue in `esten/pcd-lab-manager` (spec §20.3).

## Operations

- **Rotate the Keystone credential** yearly: create the new one, update the 1Password item, restart the
  deployment (Reloader does it on Secret change), delete the old.
- **Intermediate rollover (CA-R8):** 30 days' notice on a Gitea issue; the old and new intermediate must overlap
  in OpenBao's cert roles (Scotty's side) before the old one stops issuing.
- **Revoke:** `step ca revoke <serial>`; record the time on the revocation issue so it can be re-applied after
  a restore (CA-R12).
- **Barbican down at pod start:** the init container retries ~5 minutes, then the pod crash-loops until Barbican
  is back. A running pod is unaffected (the keys are already in memory); renewals keep working.
- **Template change:** edit `values.yaml`, run `tests/step-ca/test-provisioner-templates.sh`, merge; Reloader
  does not watch the chart's ConfigMap, so restart the deployment.

## Not done / open

- Spec §20 assumes one root: Scotty's side must accept a two-root trust bundle. Open until agreed.
- chainsaw suites for CA-AT1–AT8, AT10; the Gateway passthrough is unverified live. Pod egress to `pcd.rye.ninja` goes through the network-specific NAT64 prefix `fd97:45c2:b3a1:64:65::/96` (ADR 0023), not `64:ff9b::/96`.
- The OIDC provisioner against in-cluster Keycloak is unverified (the offline test uses JWK stand-ins).
- Restore drill rounds 1 and 2 (step 2) are not run. The Secret roll for the drill ServiceAccount follows the go-live merge.
- DNS and exposure (step 6) and the acceptance suites (step 7) follow the go-live merge; until DNS exists nothing reaches the CA.
- `REPLACE_LAB_APPLY_SOURCE_ADDRESSES` waits on Scotty's Phase 5 spec (applier-01's reserved address).
- OpenBao (`bao.rye.ninja`), its database, auto-unseal and the `agents/` mount are PR 3.
