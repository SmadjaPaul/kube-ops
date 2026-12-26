#!/usr/bin/env bash
# scripts/route-proof.sh sur un faux curl : verdicts, codes de sortie, adresse visée. Aucun réseau.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/curl" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_LOG"
case "$*" in
  *dns-query*) printf '{"Answer":[{"type":5,"data":"alias."},{"type":1,"data":"%s"}]}' "${FAKE_IP:-203.0.113.7}" ;;
  *) printf '%s' "$FAKE_ANSWER" ;;
esac
FAKE
chmod +x "$tmp/curl"
export FAKE_LOG="$tmp/log"

check() { # <nom> <sortie attendue> <texte attendu> <réponse du faux curl> <arguments...>
  local name="$1" want="$2" text="$3" out rc=0
  export FAKE_ANSWER="$4"
  shift 4
  : >"$FAKE_LOG"
  out="$(PATH="$tmp:$PATH" bash scripts/route-proof.sh "$@" 2>&1)" || rc=$?
  if [[ "$rc" != "$want" || "$out" != *"$text"* ]]; then
    echo "ROUTE_PROOF_TEST=FAIL case=$name rc=$rc out=$out" >&2
    exit 1
  fi
}
called() { grep -qF -- "$1" "$FAKE_LOG" || { echo "ROUTE_PROOF_TEST=FAIL call_absent=$1" >&2; exit 1; }; }

access="302 https://smadja.cloudflareaccess.com/cdn-cgi/access/login/x?meta=jeton"
check access 0 "CHECK access x.example.test/ PASS 302" "$access" access x.example.test
called "--resolve x.example.test:443:203.0.113.7 https://x.example.test/"
check parametres-caches 0 "/login/x"$'\n'"ROUTE_PROOF=PASS" "$access" access x.example.test/api/
check sans-access 1 "ROUTE_PROOF=FAIL" "200 " access x.example.test/
check autre-hote 1 "FAIL 302" "302 https://smadja.cloudflareaccess.com.evil.test/" access x.example.test
check autre-equipe 1 "FAIL 302" "302 https://autre.cloudflareaccess.com/" access x.example.test
check code-exact 0 "PASS 404" "404 " access x.example.test/=404
check code-exact-refus 1 "FAIL 200" "200 " access x.example.test/=404
FAKE_IP=10.0.20.192 check adresse-privee 2 "reason=private_address" "$access" access x.example.test
FAKE_IP=absente check sans-adresse 2 "reason=no_public_address" "$access" access x.example.test

check lan 0 "PASS 200" "200 " lan x.example.test
called "--resolve x.example.test:443:10.0.20.192 https://x.example.test/"
check lan-cle-exigee 0 "PASS 401" "401 " lan x.example.test/api=401
for code in 000 404 503; do check "lan-$code" 1 "FAIL $code" "$code " lan x.example.test; done

check oidc 0 "PASS 302" "302 https://auth.smadja.dev/if/flow/x/?a=b" oidc app https://x.example.test/retour
called "redirect_uri=https://x.example.test/retour"
check oidc-refus 1 "FAIL 400" "400 " oidc app https://x.example.test/retour
check oidc-erreur 1 "FAIL 302" "302 https://x.example.test/retour?error=x" oidc app https://x.example.test/retour

check usage 2 "reason=usage" "" access
check mode 2 "reason=usage" "" autre x
check hote 2 "reason=bad_host" "" lan https://x.example.test
echo "ROUTE_PROOF_TEST=PASS"
