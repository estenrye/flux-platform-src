---
name: pcd-barbican-access-rules
description: Verified 2026-11-19 on pcd.rye.ninja — a Keystone application credential with access rules can read exactly one Barbican secret's payload; Barbican uses the default Simple Crypto backend, single replica; denials are 401 not 403
metadata:
  type: reference
---

Checked live for the ca.rye.ninja / OpenBao design (V12/V33 in the pcd-lab-manager OpenBao spec;
OB-D13 auto-unseal, OB-D18 CA-key storage).

**V12 passes.** An application credential created with
`--access-rules '[{"service":"key-manager","method":"GET","path":"/v1/secrets/<uuid>/payload"}]'`
could `GET` that one payload (200) and nothing else: another secret's payload, the same secret's
metadata, `POST /v1/secrets` and a list all came back **401** (Keystone's access-rule rejection, not
Barbican's 403 — a client must treat both as "denied"). The Barbican catalog type is `key-manager`.
The init container that fetches the CA and unseal keys can therefore hold a credential that reads only
those secrets.

**V33: the backend is Simple Crypto.** `/etc/barbican/barbican.conf` in the `barbican-api` pod has no
`[secretstore]`, PKCS#11 or KMIP section, so Barbican uses the default plugin: one KEK in plain text in
the config, the only protection for every stored secret. Keys in Barbican are as safe as PCD's control
plane, not HSM-grade (OB-D18 already accepts this). `barbican-api` is **one replica** (`kubectl -n pcd`
on the PCD host), so a cold start needs an init container that retries.

**How to apply.** `ssh ubuntu@pcd.rye.ninja`, `sudo`, `source /root/openstackrc` gives the OpenStack CLI.
The rc file is scoped to the `service` project, where the user has `admin`; an application credential
made there inherits all of that user's roles (admin, manager, member, reader, load-balancer_*) — **create
the production credential in a dedicated tenant project, as a non-admin user.** Correction 2026-11-29: a credential with `--role reader` gets Keystone-pass but Barbican **403** on the payload; `--role member` works (PCD has no `creator`/`observer`), verified 200 on the 3 payloads and 401 on metadata and list. The access rules, not the role, are the bound.
`openstack application credential create` with `-f json` printed keys that did not match `["id"]`; use
`-f shell -c id -c secret` or `-f value` when scripting. Do not paste a credential's secret into chat or
logs (one was printed during the test and deleted straight away).

See [[step-ca-core-infra]] for where this is used. The probe left nothing behind (credential and both
test secrets deleted; `talos-secrets-kms` untouched).
