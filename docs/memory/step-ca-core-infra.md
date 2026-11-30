---
name: step-ca-core-infra
description: Status of the new ca.rye.ninja (step-ca on core-infra) build for Scotty's OpenBao consumption spec — what PR 1 contains, what is held, and the human gates
metadata:
  type: project
---

Spec: `pcd-lab-manager/docs/superpowers/specs/2026-11-17-openbao-consumption-design.md` §20 (CA-R1–R18,
CA-AT1–AT10); plan: `…/plans/2026-11-17-openbao-consumption.md`. core-infra is the implementation agent's
side; the lab-side consumer work is Scotty's plan Tasks 1–11. `ca` goes live before `bao.rye.ninja`.

**PR 1 (branch `feat/step-ca-core-infra`, 2026-11-19):** `applications/step-ca-db` (CNPG ×3, barman to
SeaweedFS bucket `step-ca-db-barman`, role `StepCaDbBarman`, 03:00 UTC; wired into `clusters/core-infra`),
`applications/step-ca` (rewritten; **not wired**), Keycloak client `step-ca` (public, PKCE) + group
`ACL_StepCA_Admin`, a Keycloak ingress rule for step-ca, `tests/step-ca/test-provisioner-templates.sh`,
runbook `docs/runbooks/step-ca.md`, ADR 0032.

**Root design changed 2026-11-28 (ADR 0032 amendment):** two P-256 roots on two Nitrokey 3A Minis (fw 1.9.1,
PIV slot 9C, non-exportable); A signs, B is a trusted standby, both in the trust bundle from day one. Why: the
HSM 2 on hand is already initialized (`lab-hsm`, apt + old RSA root keys) with a lost SO-PIN (10 of 15 tries left,
do not guess further), and NK3 PIV imports only RSA-2048 (no P-256 import, no export, so no DKEK-style backup).
Open: Scotty must accept a two-root bundle (spec §20 assumes one). Ceremony tooling on Rocky live ISO needs the
CRB/EPEL repos, `pcsc-lite-devel`, `pynitrokey[pcsc]`; `nitropy` PIV commands are unverified until run.

**Ceremony progress (2026-11-28/29):** root A done on NK3 token A (serial `B3838C3A…`): admin key, PIN, PUK
changed and saved in 1Password; P-256 key generated on-device in slot 9C; root self-signed through the PKCS#11
provider, `CN=Ryezone Labs Root A,O=Ryezone Labs`, CA:TRUE pathlen:1, 2026-11-29 to 2036-11-26 UTC, verified
(`openssl verify` OK, same key as the token). Root A SHA-256 fingerprint
`3A:10:CC:CF:8B:AC:EA:50:F4:9C:60:53:49:96:DB:CD:32:E4:8B:BE:FE:3F:C0:35:E0:00:57:F1:93:A5:22:95`, written back
to slot 9C and verified. Root B on token B (serial `C086EAE6…`, upgraded from firmware 1.1.0, which had no PIV):
same procedure, `CN=Ryezone Labs Root B,O=Ryezone Labs`, 2026-11-29 to 2036-11-26 UTC, signed and verified
(`openssl verify` OK, same key). Root B SHA-256 fingerprint
`9F:9A:B1:BB:C1:6B:29:7C:69:59:C1:0E:ED:D5:C5:CA:E7:09:4B:60:C8:14:52:29:16:81:6B:35:74:47:5B:5E`. Both roots written back
and copied off the ISO. Intermediate (`CN=Ryezone Labs Intermediate CA`, SHA-256
`68:0E:F0:91:6C:6A:B2:0C:41:47:0B:8D:64:82:FA:1C:08:44:0A:D6:F6:82:FC:4B:A5:99:C7:5E:CE:45:13:C2`, signed by root A
2026-11-29, valid to 2027-11-29) and both Ed25519 SSH CA keys generated on the ISO in tmpfs and stored in
Barbican (project `step-ca`, user `step-ca-admin`); UUIDs and public material are in the repo. The Keystone
application credential (`--role member`; `reader` alone gives 403) passes the probe (3 payloads 200, metadata
and list 401); 1Password item `step-ca-barbican-credential` fields `username` and `credential`. Still to do:
go-live PR (wire the app), DNS and exposure, acceptance tests, store tokens
A and B apart, Scotty's two-root agreement. `private-key-explore.sh` on the Ventoy stick holds a literal PIN. Details that worked: the ISO used `openssl req -x509 -provider pkcs11` with a short key URI
(`token=…;id=%02;type=private?pin-value=…`), `pkcs11-tool -l` needs a TTY for the PIN, and `nitropy … admin-auth`
takes the admin key as 48 hex digits (3DES default) as an argument.

**Held until the human steps in the runbook:** the offline root ceremony (two NK3 roots, see above),
the PCD tenant + Barbican secrets + application credential ([[pcd-barbican-access-rules]]), the 1Password
item `step-ca-barbican-credential`, and filling `resources/pki.configmap.yaml` and the Barbican ids. The pod
fails closed on placeholders. The `lab-apply` `source-address` in the `agent-scotty-ssh` template was a placeholder; since
2026-11-30 it is `192.168.122.10/32,fdcf:d107:898e:122::10/128` (applier-01, same as `lab_apply_from` in pcd-lab-manager).

**Old root `6cdc50de…` (controlplane, see [[step-ca-connectivity-validation]]) is retired**; the new root is
minted fresh, so anything still pinning the old fingerprint must re-bootstrap.

Template/policy findings: [[step-ca-template-name-enforcement]]. Still unverified live: TLSRoute passthrough on
`external-dedicated` (V4), OIDC provisioner against in-cluster Keycloak.

**Rollout 2026-11-29 (PR #380 + render #259 merged):** `step-ca-db` runs 3/3, archiving `True`, manual backup
`step-ca-db-manual-20261129` completed, Keycloak config Job ran clean. Fixes on the way: the bucket hook failed once
with "Not current leader" (retry fine); the live `seaweedfs-iam-config` lacked `StepCaDbBarman` until the Secret was
deleted and the filers restarted (STS signing key rotated, no visible harm). Go-live PR `feat/step-ca-go-live` wires
the app, adds the `step-ca-db-drill` trust statement and `tests/step-ca/restore-drill.cluster.yaml`. Drill plan is in
the runbook (round 1 mechanics, round 2 CA-AT8 after acceptance). Cluster access: [[reference-kubeconfig]] is in the
user memory, `KUBECONFIG=~/.kube/kubeconfig`.

**NAT64 for Barbican (found 2026-11-29):** `pcd.rye.ninja` is private IPv4 `10.45.45.45`, so pods reach it through the
network-specific prefix `fd97:45c2:b3a1:64:65::/96` (static AAAA in cluster DNS, ADR 0023 amendment), not
`64:ff9b::/96`. The step-ca NetworkPolicy allowed the wrong prefix in PR 1; fixed in the egress PR. The PodSecurity
fix (`seccompProfile: RuntimeDefault`) works: the step-ca image runs on core-infra.

**Live acceptance 2026-11-30:** DNS fixed (AAAA only); passthrough verified; clients use `https://ca.rye.ninja`, no
port (9000 is the container port). AT1 to AT5, AT8 (drill round 2: live and restored counts equal, 3 revoked
serials same md5) and AT10 pass; only AT6/AT7 (OpenBao) remain, plus a real `lab-apply` login from applier-01. Two template bugs only a real OIDC login showed
(#385, #386): an OIDC provisioner replaces `.SANs`/`.Subject.CommonName` with the login's identity, so the
`agent-scotty` template reads `.Insecure.CR`; the offline test now keeps OIDC against a fake local issuer.
Off-cluster `step ca token` fails (in-cluster `configurationEndpoint`; pods cannot reach `id.rye.ninja`): use
`step oauth` plus `step ca sign --token` (runbook). OIDC tokens are single use; step-ca logs the whole `ott` on a
failed request. The drill needs `pg_switch_wal()` and an `Archived WAL file` first. See [[step-ca-template-name-enforcement]].

**AT10 findings (2026-11-30, #388, #389, #390):** step-ca OIDC provisioners issue SSH USER certs only ("got host, want
user"), so host certs come from `agent-scotty-ssh` (X5C, principals short name + FQDN in `lab.rye.local`, no IPs/root,
30 d) and renew via a new `sshpop` provisioner; spec CA-R9 needs Scotty's agreement. An OIDC provisioner also adds
the login's email to `.Principals` and sets the key ID to it, so `human-esten`'s template reads
`.Insecure.CR.Principals` (cert key ID = the login's email). `lab-apply` `source-address` is now
`192.168.122.10/32,fdcf:d107:898e:122::10/128` (= `lab_apply_from` in pcd-lab-manager), enforced by `sshd` in a local
test; unverified from the real applier (NAT?). A throwaway `sshd` on macOS needs `StrictModes no`.
