---
name: eso-createdonce-trust-policy-edits
description: How to change the CreatedOnce seaweedfs-iam-config Secret (trust policies); live patches are reverted, spec changes do not re-render
metadata:
  type: project
---

`seaweedfs-iam-config` is an ExternalSecret with `refreshPolicy: CreatedOnce`.

- A live patch of the Secret is reverted by ESO within seconds (data-hash drift), even for CreatedOnce.
- A merged change to the ExternalSecret template does **not** update the existing Secret.
- What works: merge the template change, then patch the Secret with the same new content; ESO sees drift, re-renders from
  the new template, and the result persists. Then `kubectl -n seaweedfs rollout restart sts/seaweedfs-filer`: the filers
  read the IAM config only at start.
- Used for the Harbor restore drill (2026-11-15, `docs/runbooks/harbor.md`); the trust entry for `harbor-db-drill` was
  temporary.

Related: [[harbor-phase1-gotchas]].

**Correction 2026-11-29:** the signing key comes from an ESO `Password` generator, so *every* re-render of the
template draws a new key, whether you delete the Secret (the header of `eso.external-secret.iam-config.yaml`) or patch
it to force a re-render. The key rotates either way. For the StepCaDbBarman roll-out (delete, then filer rolling
restart) nothing visible broke: all seven CNPG databases kept `ContinuousArchiving=True`. Baseline and re-check
`kubectl get clusters.postgresql.cnpg.io -A` around it. Deleting leaves a gap with no Secret (ESO recreated it within
seconds here).
