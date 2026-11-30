#!/usr/bin/env bash
# Offline test of the step-ca provisioner claims, X.509 name template and SSH templates in
# applications/step-ca/base/values.yaml, against a throwaway local step-ca of the same version.
#
# What it covers: the per-agent identity rule (one URI SAN spiffe://agents.rye.ninja/scotty/<consumer>,
# CN, no DNS SAN, clientAuth only, 30 d), mTLS renewal, the SSH principal policy and the per-principal
# SSH options (source-address, no pty for lab-apply). The OIDC provisioners are kept as OIDC and pointed
# at a local fake issuer (a static discovery document + JWKS served by python, ID tokens signed with a
# throwaway key), because an OIDC provisioner REPLACES .SANs and .Subject.CommonName with the login's
# identity: a JWK stand-in hid that and the live CA refused every CSR (2026-11-30). What it cannot cover:
# the real Keycloak login (MFA, groups mapping) and Barbican/Postgres: CA-AT2..AT10 against the live CA
# (docs/runbooks/step-ca.md).
#
# Needs: step, step-ca, yq (mikefarah), python3. Exits non-zero on the first failed expectation.
set -euo pipefail
cd "$(dirname "$0")/../.."
VALUES=applications/step-ca/base/values.yaml
W=$(mktemp -d); # CAPID is unset until step-ca starts; an unguarded `kill ${CAPID:-0}` would signal the whole process group.
trap '[ -z "${CAPID:-}" ] || kill "$CAPID" 2>/dev/null || true; [ -z "${IDPID:-}" ] || kill "$IDPID" 2>/dev/null || true; rm -rf "$W"' EXIT
export STEPPATH=$W/sp; mkdir -p "$STEPPATH"/{certs,secrets,config}
PORT=${PORT:-19443}
IDP_PORT=${IDP_PORT:-19500}
ISS=http://127.0.0.1:$IDP_PORT
fail() { echo "FAIL: $*" >&2; exit 1; }

# --- static check: step-ca identifies an OIDC provisioner by issuer + client ID and will not start with
# two that share both ("cannot add multiple provisioners with the same id", found live 2026-11-29).
dups=$(yq '[.inject.config.files."ca.json".authority.provisioners[] | select(.type == "OIDC") | .configurationEndpoint + " " + .clientID] | group_by(.) | map(select(length > 1)) | length' "$VALUES")
[ "$dups" = "0" ] || fail "two OIDC provisioners in values.yaml share a configurationEndpoint and clientID"
echo "ok   no two OIDC provisioners share an issuer and client ID"

# --- PKI + keys ---------------------------------------------------------------------------
step certificate create "Test Root" "$STEPPATH/certs/root_ca.crt" "$STEPPATH/secrets/root_ca_key" --profile root-ca --kty EC --curve P-256 --no-password --insecure >/dev/null 2>&1
step certificate create "Test Intermediate" "$STEPPATH/certs/intermediate_ca.crt" "$STEPPATH/secrets/intermediate_ca_key" --profile intermediate-ca --ca "$STEPPATH/certs/root_ca.crt" --ca-key "$STEPPATH/secrets/root_ca_key" --kty EC --curve P-256 --no-password --insecure >/dev/null 2>&1
step crypto keypair "$W/ssh_user.pub" "$STEPPATH/secrets/ssh_user_ca_key" --kty OKP --curve Ed25519 --no-password --insecure --format ssh >/dev/null 2>&1 || ssh-keygen -q -t ed25519 -N '' -f "$STEPPATH/secrets/ssh_user_ca_key" >/dev/null
step crypto keypair "$W/ssh_host.pub" "$STEPPATH/secrets/ssh_host_ca_key" --kty OKP --curve Ed25519 --no-password --insecure --format ssh >/dev/null 2>&1 || ssh-keygen -q -t ed25519 -N '' -f "$STEPPATH/secrets/ssh_host_ca_key" >/dev/null
# Fake OIDC issuer: RSA signing key, static discovery + JWKS over http.
step crypto jwk create "$W/idp.pub" "$W/idp.json" --kty RSA --size 2048 --use sig --alg RS256 --kid idp1 --no-password --insecure >/dev/null 2>&1
mkdir -p "$W/idp/.well-known"
W="$W" ISS="$ISS" python3 -I - <<'PY'
import json, os
w, iss = os.environ["W"], os.environ["ISS"]
json.dump({"keys": [json.load(open(f"{w}/idp.pub"))]}, open(f"{w}/idp/jwks.json", "w"))
json.dump({"issuer": iss, "authorization_endpoint": iss + "/auth", "token_endpoint": iss + "/token", "jwks_uri": iss + "/jwks.json",
           "id_token_signing_alg_values_supported": ["RS256"], "response_types_supported": ["code"], "subject_types_supported": ["public"]},
          open(f"{w}/idp/.well-known/openid-configuration", "w"))
PY
(cd "$W/idp" && exec python3 -I -m http.server "$IDP_PORT" --bind 127.0.0.1 >/dev/null 2>&1) & IDPID=$!
sleep 0.5

# --- ca.json from values.yaml, with the OIDC issuer and paths/db made local --------------------------
yq -o=json '.inject.config.files."ca.json"' "$VALUES" > "$W/ca.values.json"
INTERMEDIATE_B64=$(base64 < "$STEPPATH/certs/intermediate_ca.crt" | tr -d '\n')
W="$W" PORT="$PORT" STEPPATH="$STEPPATH" INTERMEDIATE_B64="$INTERMEDIATE_B64" ISS="$ISS" python3 -I - <<'PY'
import json, os
w, sp = os.environ["W"], os.environ["STEPPATH"]
c = json.load(open(f"{w}/ca.values.json"))
c["root"], c["crt"], c["key"] = f"{sp}/certs/root_ca.crt", f"{sp}/certs/intermediate_ca.crt", f"{sp}/secrets/intermediate_ca_key"
c["ssh"] = {"hostKey": f"{sp}/secrets/ssh_host_ca_key", "userKey": f"{sp}/secrets/ssh_user_ca_key"}
c["address"], c["insecureAddress"] = f"127.0.0.1:{os.environ['PORT']}", ""
del c["insecureAddress"]
c["dnsNames"] = ["localhost", "127.0.0.1"]
c["db"] = {"type": "badgerv2", "dataSource": f"{w}/db"}
c["crl"] = {"enabled": False}
for p in c["authority"]["provisioners"]:
    if p["type"] == "OIDC":
        p["configurationEndpoint"] = os.environ["ISS"] + "/.well-known/openid-configuration"
    if p["type"] == "X5C":
        p["roots"] = os.environ["INTERMEDIATE_B64"]
json.dump(c, open(f"{sp}/config/ca.json", "w"))
PY
step-ca "$STEPPATH/config/ca.json" --password-file /dev/null >"$W/ca.log" 2>&1 & CAPID=$!
for _ in $(seq 1 30); do grep -q "Serving HTTPS" "$W/ca.log" && break; sleep 0.3; done
grep -q "Serving HTTPS" "$W/ca.log" || { cat "$W/ca.log" >&2; fail "step-ca did not start with the values.yaml config"; }
FP=$(grep "Root Fingerprint" "$W/ca.log" | awk '{print $NF}')
step ca bootstrap --ca-url "https://127.0.0.1:$PORT" --fingerprint "$FP" --force >/dev/null 2>&1

# --- helpers --------------------------------------------------------------------------------------
id_token() { # [audience] ->  -> an ID token for the fake issuer: the login identity, NOT the CSR's names
  local now; now=$(date +%s)
  printf '{"iss":"%s","aud":"%s","sub":"login-user","email":"esten@example.com","email_verified":true,"groups":["ACL_StepCA_Admin"],"iat":%s,"nbf":%s,"exp":%s}' "$ISS" "${1:-step-ca}" "$now" "$now" "$((now+300))" \
    | step crypto jwt sign --key "$W/idp.json" --kid idp1 --alg RS256 --iss "$ISS" --aud "${1:-step-ca}" --subtle 2>/dev/null | tail -1
}
strip() { sed 's/\x1b\[[0-9;]*m//g'; }
sign() { # name provisioner cn san... -> exit 0 if issued
  local n=$1 prov=$2 cn=$3; shift 3; local args=() u
  for u in "$@"; do args+=(--san "$u"); done
  step certificate create "$cn" "$W/$n.csr" "$W/$n.key" --csr --kty EC --curve P-256 --no-password --insecure -f ${args[@]+"${args[@]}"} >/dev/null 2>&1
  local tok; tok=$(id_token step-ca) # agent-scotty is OIDC with clientID step-ca
  step ca sign --force --token "$tok" "$W/$n.csr" "$W/$n.crt" >"$W/$n.out" 2>&1
}
expect_ok()   { sign "$@" || { strip <"$W/$1.out" >&2; fail "expected issuance: $1"; }; echo "ok   $1"; }
expect_deny() { if sign "$@"; then fail "expected refusal, certificate issued: $1"; fi; echo "deny $1 ($(strip <"$W/$1.out" | grep -o 'could not be completed: [^.]*' | head -1))"; }
URI=spiffe://agents.rye.ninja/scotty

# --- X.509 identity rule (CA-AT2, CA-AT3) -----------------------------------------------------------
expect_ok   applier agent-scotty scotty-applier "$URI/applier"
expect_ok   runtime agent-scotty scotty-runtime "$URI/runtime"
# The OIDC login supplies CN "login-user" and an email SAN of its own; neither may reach the certificate.
expect_deny email-san agent-scotty scotty-applier "$URI/applier" esten@example.com
expect_deny other-agent agent-scotty scotty-applier spiffe://agents.rye.ninja/evil/applier
expect_deny unknown-consumer agent-scotty scotty-applier "$URI/admin"
expect_deny trailing-path agent-scotty scotty-applier "$URI/applier/x"
expect_deny bad-cn agent-scotty root "$URI/applier"
expect_deny dns-san agent-scotty scotty-applier "$URI/applier" dns:evil.example
expect_deny two-uris agent-scotty scotty-applier "$URI/applier" "$URI/runtime"
expect_deny no-san agent-scotty scotty-applier
J=$(step certificate inspect "$W/applier.crt" --format json)
J=$J python3 -I - <<'PY'
import json, os
d = json.loads(os.environ["J"]); e = d["extensions"]
assert e["extended_key_usage"] == {"client_auth": True}, e["extended_key_usage"]
assert e["subject_alt_name"] == {"uniform_resource_identifiers": ["spiffe://agents.rye.ninja/scotty/applier"]}, e["subject_alt_name"]
assert not e.get("basic_constraints", {}).get("is_ca"), "leaf must not be a CA"
assert 720*3600 <= d["validity"]["length"] <= 720*3600+120, d["validity"]["length"]
PY
echo "ok   leaf: clientAuth only, one URI SAN, 720h, not a CA"

# --- renewal over mTLS keeps the identity (CA-AT4, first half) -------------------------------------------
step ca renew --force --out="$W/applier.renewed.crt" "$W/applier.crt" "$W/applier.key" >/dev/null 2>&1 || fail "renewal failed"
step certificate inspect "$W/applier.renewed.crt" --format json | grep -q 'spiffe://agents.rye.ninja/scotty/applier' || fail "renewed cert lost its URI SAN"
echo "ok   renewal keeps the URI SAN"

# --- SSH (CA-AT10 subset): X5C provisioner swaps the client cert for a user cert --------------------
ssh_cert() { # principal keyfile -> prints ssh-keygen -L, exit non-zero if refused
  local pr=$1 k=$2
  rm -f "$W/$k" "$W/$k.pub" "$W/$k-cert.pub"; ssh-keygen -q -t ed25519 -N '' -f "$W/$k"
  step ssh certificate --provisioner agent-scotty-ssh --x5c-cert "$W/applier.crt" --x5c-key "$W/applier.key" \
    --sign --principal "$pr" --force --no-password --insecure "$pr" "$W/$k.pub" >"$W/$k.out" 2>&1 && ssh-keygen -L -f "$W/$k-cert.pub"
}
for pr in scotty lab-apply; do
  ssh_cert "$pr" "k-$pr" >"$W/L-$pr" || { strip <"$W/k-$pr.out" >&2; fail "SSH user cert for $pr refused"; }
done
ssh_cert root k-root >/dev/null && fail "principal root must be refused"; echo "deny ssh principal root"
ssh_cert esten k-esten >/dev/null && fail "principal esten must be refused for agent-scotty-ssh"; echo "deny ssh principal esten via agent-scotty-ssh"
grep -q "source-address *192.168.122.10/32,fdcf:d107:898e:122::10/128$" "$W/L-lab-apply" || fail "lab-apply cert must pin source-address to applier-01's reserved addresses"
! grep -rq "REPLACE_" "$VALUES" || fail "values.yaml still has a REPLACE_ placeholder"
! grep -q "permit-pty" "$W/L-lab-apply" || fail "lab-apply cert must not allow a pty"
! grep -Eq "permit-(port|agent|X11)-forwarding" "$W/L-lab-apply" || fail "lab-apply cert must not allow forwarding"
grep -q "permit-pty" "$W/L-scotty" || fail "scotty cert should allow a pty"
! grep -q "source-address" "$W/L-scotty" || fail "scotty cert must not carry lab-apply's source-address"
echo "ok   ssh: principals {scotty, lab-apply}; lab-apply pinned + no pty/forwarding; scotty pty only"
# --- SSH HOST certs (CA-R9, CA-AT10) ---------------------------------------------------------------------
# step-ca's OIDC provisioners issue SSH USER certs only ("ssh certificate type does not match - got host, want
# user", found live 2026-11-30), so the lab's host certs come from the X5C provisioner: a host swaps its X.509
# client cert for a host cert, and renews it with `step ssh renew` (SSHPOP provisioner).
host_cert() { # name principal... -> exit 0 if issued
  local n=$1; shift; local pa=() p
  for p in "$@"; do pa+=(--principal "$p"); done
  rm -f "$W/$n" "$W/$n.pub" "$W/$n-cert.pub"; ssh-keygen -q -t ed25519 -N '' -f "$W/$n"
  step ssh certificate --host --sign --provisioner agent-scotty-ssh --x5c-cert "$W/applier.crt" --x5c-key "$W/applier.key" \
    "${pa[@]}" --force --no-password --insecure testhost.lab.rye.local "$W/$n.pub" >"$W/$n.out" 2>&1
}
host_cert host-ok testhost testhost.lab.rye.local || { strip <"$W/host-ok.out" >&2; fail "SSH host cert for the lab domain refused"; }
ssh-keygen -L -f "$W/host-ok-cert.pub" > "$W/L-host"
grep -q "host certificate" "$W/L-host" || fail "not a host certificate"
! grep -Eq "permit-|source-address" "$W/L-host" || fail "host cert must carry no user extensions or options"
echo "ok   ssh host cert: short name + FQDN, no extensions"
host_cert host-root root && fail "host principal root must be refused"; echo "deny ssh host principal root"
host_cert host-ip 10.0.0.1 && fail "host IP principal must be refused"; echo "deny ssh host principal IP"
host_cert host-other testhost.example.com && fail "host principal outside the lab domain must be refused"; echo "deny ssh host principal outside the lab domain"
step ssh renew --force "$W/host-ok-cert.pub" "$W/host-ok" >"$W/renew.out" 2>&1 || { strip <"$W/renew.out" >&2; fail "step ssh renew failed"; }
echo "ok   step ssh renew"
# --- human-esten (OIDC, client step-ca-human): esten's SSH USER certs, principal esten only (OB-D21) -----------
human_cert() { # name principal -> exit 0 if issued
  local n=$1 pr=$2
  rm -f "$W/$n" "$W/$n.pub" "$W/$n-cert.pub"; ssh-keygen -q -t ed25519 -N '' -f "$W/$n"
  step ssh certificate --sign --provisioner human-esten --token "$(id_token step-ca-human)" --principal "$pr" --force --no-password --insecure esten "$W/$n.pub" >"$W/$n.out" 2>&1
}
human_cert human-ok esten || { strip <"$W/human-ok.out" >&2; fail "human-esten refused principal esten"; }
ssh-keygen -L -f "$W/human-ok-cert.pub" > "$W/L-human"
grep -q "permit-pty" "$W/L-human" || fail "human-esten cert should allow a pty"
! grep -Eq "permit-(port|agent|X11)-forwarding|source-address" "$W/L-human" || fail "human-esten cert must not allow forwarding"
[ "$(sed -n '/Principals:/,/Critical/p' "$W/L-human" | grep -vE 'Principals|Critical' | tr -d ' \n')" = "esten" ] || fail "human-esten cert principals must be exactly esten"
echo "ok   human-esten: principal exactly esten, pty only"
human_cert human-root root && fail "human-esten must refuse root"; echo "deny human-esten principal root"
human_cert human-other scotty && fail "human-esten must refuse scotty"; echo "deny human-esten principal scotty"
echo "ALL PASSED"
