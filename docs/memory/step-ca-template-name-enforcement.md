---
name: step-ca-template-name-enforcement
description: step-ca cannot restrict a URI SAN's path via X.509 name policy; per-agent identity and SSH principals are enforced in provisioner templates with regexMatch and fail (tested offline); SSH policy blocks did not restrict principals
metadata:
  type: project
---

Found while building `applications/step-ca` (2026-11-19, step-ca 0.30.2).

- **X.509 name constraints only match a URI's host**, so `spiffe://agents.rye.ninja/<agent>/*` cannot
  be enforced as a policy (it would admit every agent's path). The per-agent rule is the provisioner's
  **x509 template**: `{{ fail "…" }}` plus `regexMatch` on `.SANs` and `.Subject.CommonName`. A refused
  CSR returns the `fail` text to the client. The template also pins `extKeyUsage: clientAuth`, so the
  OIDC provisioner's default of copying the user's email into the SANs never happens.
- **SSH:** `options.ssh.policy.user.allow.principal` did not restrict principals in the offline test
  (a `root` cert was issued). The same `fail`/`regexMatch` approach in `options.ssh.template` works and
  also sets per-principal extensions/critical options (`source-address` for `lab-apply`; no pty for it).
  The values live in `applications/step-ca/base/values.yaml`.
- **step-ca fetches an OIDC provisioner's discovery document at start**, so it cannot be started offline
  with OIDC configured. `tests/step-ca/test-provisioner-templates.sh` swaps OIDC for JWK provisioners
  with identical claims and templates; the OIDC login itself is only testable live (CA-AT2/AT3).
- The script runs a real local step-ca 0.30.2 on the config extracted from `values.yaml` with `yq`; it is
  the regression test for any template change. Needs `step`, `step-ca`, `yq`, `python3`.
- zsh does not word-split an unquoted `$var`; loops that pass "a b c" to a script need `${=var}`.

Related: [[step-ca-core-infra]].

**Correction 2026-11-30 (live):** for an OIDC provisioner, `.SANs` and `.Subject.CommonName` in the template are the login's
identity (email + `<issuer>#<sub>`, CN = token subject), not the CSR's. Read the CSR via `.Insecure.CR` (URIs, DNSNames,
IPAddresses, EmailAddresses, Subject.CommonName). A JWK stand-in in the offline test hid this; the test now uses OIDC against a
local fake issuer.
Same for SSH: `.Principals` gains the login email and `.KeyID` becomes the email; read the request from
`.Insecure.CR.Principals`. OIDC provisioners cannot issue SSH host certs at all (X5C does; see [[step-ca-core-infra]]).
