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
   - **Results.** Round 1 (2026-11-30): healthy in about 4 minutes, schema equal to live, trust statement works
     (data not compared; the database was empty). **Round 2 (2026-11-30, CA-AT8 passed):** live held 5 issued and 3
     revoked certificates, 6 `used_ott`, 1 CRL row (from AT2, AT4, AT5); `pg_switch_wal()` and a wait for `Archived
     WAL file`; restore healthy in 5 min 10 s; every non-empty table's count equal and the revoked serials' md5
     equal. Compare with a per-table `count(*)` via `query_to_xml` in both databases. Anything revoked after the
     last archived WAL must be re-applied from the revocation log (CA-R12).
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
   the `lab-apply` `source-address` (`192.168.122.10/32,fdcf:d107:898e:122::10/128`, applier-01's reserved addresses,
   the same as `lab_apply_from` in `pcd-lab-manager/ansible/roles/lab_apply/defaults/main.yml`; set 2026-11-30, keep
   the two in step); `applications/step-ca/base` is uncommented in `clusters/core-infra/kustomization.yaml` by the
   go-live PR.
6. **DNS and exposure (done 2026-11-30):** `ca.rye.ninja` has an AAAA record for `step-ca-gateway`'s address
   (IPv6 only). Verified from outside: TLS passthrough on `external-dedicated` serves step-ca's own certificate,
   `/health`, `/root/<fp>` (200 for roots A and B, 404 for a wrong fingerprint or the intermediate's), `/roots.pem`
   (two roots) and `/1.0/crl` (HTTP and HTTPS). **Clients use `https://ca.rye.ninja` with no port.** Port 9000 is
   only the container's listen port (the Service maps 443 to 9000); the startup log line "primary server URL
   is https://ca.rye.ninja:9000" is cosmetic. UniFi zone rules for the gateway host and `fw-01`'s transit
   address are esten's (CA-R10).
7. **Acceptance (2026-11-30, by hand from a Mac; no chainsaw suites yet):**
   AT1 pass. AT2 pass (CN, one URI SAN, clientAuth only, 30 d, chain verifies, no email SAN). AT3 pass live (800 h
   refused: "more than the authorized maximum certificate duration of 720h1m0s"; a Keycloak user outside
   `ACL_StepCA_Admin` refused; the name cases run offline against a fake OIDC issuer). AT4 pass (renew before
   expiry; a 5-minute cert refused after `notAfter`). AT5 pass (`step ca revoke --cert --key`, renew refused,
   serial in `/1.0/crl`). AT8 pass (drill round 2). **AT10 pass** (X5C user certs `scotty` and `lab-apply`, `root` and
   `esten` refused; host cert with short name + FQDN, 30 d, no extensions, `root`/IP/out-of-domain refused,
   `step ssh renew` works; `human-esten` user cert principal `esten`, pty only; a throwaway `sshd` with
   `TrustedUserCAKeys` + `AuthorizedPrincipalsFile` accepts the user certs, a client with `@cert-authority` accepts the
   host and refuses another host name, port forwarding is refused, the 5-minute cert is refused after expiry,
   `lab-apply` is refused from 127.0.0.1 by `source-address`). For a throwaway `sshd` on a Mac set `StrictModes no`
   (it rejects `/tmp`). **Still to run:** AT6 and AT7 (need OpenBao), and a real `lab-apply` login from applier-01
   (does `sshd` see applier-01's own address?). There is no `agent-test` provisioner: AT2 to AT5 ran on
   `agent-scotty` with consumer `applier`, and the certificates were revoked or expired. Each login-bound token is
   single use, so every issuance and every refusal needs its own login. Post root and intermediate PEMs and
   fingerprints, and the SSH CA public keys, as a comment on the
   trust-material issue in `esten/pcd-lab-manager` (spec §20.3).

## Getting a first certificate from outside the cluster

`step ca token` does not work off-cluster: the OIDC provisioners' `configurationEndpoint` is the in-cluster
Keycloak service (pods cannot reach `id.rye.ninja`, the hairpin), and the CLI reads that URL. Log in with
`step oauth` against the public issuer and pass the ID token to `step ca sign`:

```
step oauth --oidc --provider https://id.rye.ninja/realms/ryezone-labs/.well-known/openid-configuration \
  --client-id step-ca --listen 127.0.0.1:10000 --bare > idtoken      # client step-ca-human for human-esten
step ca sign csr.pem leaf.crt --token "$(cat idtoken)" --provisioner agent-scotty \
  --ca-url https://ca.rye.ninja --root rootA.crt --not-after 720h
```

Generate the CSR on the client with exactly one URI SAN and the CN the template allows. The OIDC provisioner
**replaces** `.SANs` and `.Subject.CommonName` in the template with the login's identity (user email and
`<issuer>#<sub>`; CN = token subject). The template reads the CSR from `.Insecure.CR` instead. step-ca logs the
whole token (`ott`) on a failed request: trim that field before pasting logs anywhere.

**SSH host certs do not come from an OIDC provisioner.** step-ca's OIDC provisioners issue SSH user certs only
(`ssh certificate type does not match - got host, want user`), so CA-R9's "agent-<name> issues host certs" is
implemented on `agent-scotty-ssh` (X5C): a lab host swaps its X.509 client cert for a host cert
(`step ssh certificate --host --sign --provisioner agent-scotty-ssh --x5c-cert ... --x5c-key ...`), principals short
name and FQDN in `lab.rye.local` (or `pcd-lab-manager`), no IPs, no `root`, 30 d, and renews it with
`step ssh renew` (the `sshpop` provisioner). Scotty's spec should say so.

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
- AT6 and AT7 (OpenBao); chainsaw suites are not written (the checks above were run by hand).
- CA-R9 says `agent-<name>` (OIDC) issues host certs; step-ca's OIDC provisioners issue SSH user certs only, so host
  certs come from `agent-scotty-ssh` (X5C) and renew through the `sshpop` provisioner. Scotty's spec must say so.
- The `lab-apply` `source-address` is set to applier-01's reserved addresses; unverified end to end: the address `sshd`
  on the gateway sees must be the applier's own (a NAT in between would make every `lab-apply` login fail).
- OpenBao (`bao.rye.ninja`), its database, auto-unseal and the `agents/` mount are PR 3.
- Helm's `step-certificates-test-connection` pod is recreated by Flux and sits in `Error`; harmless.
