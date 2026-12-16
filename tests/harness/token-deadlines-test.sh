#!/usr/bin/env bash
# PRD-205 : releve des echeances et des rappels des jetons Home Assistant / Music Assistant.
# Hors ligne : fixtures synthetiques et faux serveur Music Assistant local (doublure) ; aucun cluster, aucun jeton reel, aucune rotation declenchee.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
stack="$root/k8s/infrastructure/monitoring/prometheus-stack"
fail() { echo "TOKEN_DEADLINES_TEST=FAIL $*" >&2; exit 1; }

python3 -I "$root/tests/harness/token-deadlines-test.py" || fail "tests du releve"

# La regle de rappel doit etre une ressource du root (sinon Argo ne la deploie pas) et le
# registre doit etre publie : les deux sont cites par la kustomization prometheus-stack.
grep -qE '^ +- token-deadlines-rules\.yaml$' "$stack/kustomization.yaml" && grep -qE '^ +- token-deadlines\.json$' "$stack/kustomization.yaml" ||
  fail "la kustomization prometheus-stack ne cite ni la regle de rappel ni le registre"

# Le runbook porte la procedure de renouvellement du jeton MA administrateur ; l'alerte a son entree dans le runbook des alertes.
for needle in 'ma-reconcile-token' 'token-deadlines.json' 'scripts/token-deadlines.py' \
               'scripts/ma-admin-token-check.sh' 'auth/token/create' 'auth/token/revoke'; do
  grep -q -- "$needle" "$root/docs/runbooks/music-assistant-reconcile.md" ||
    fail "le runbook Music Assistant ne cite pas $needle"
done
grep -q 'MaHomeAssistantTokenExpiring' "$root/docs/operations/alert-runbooks.md" ||
  fail "l'alerte MaHomeAssistantTokenExpiring n'a pas de runbook"

# La commande de patch du runbook doit transmettre la valeur saisie (canary), pas le nom de la variable, et ne jamais l'exposer dans les arguments du processus (just factice : ARGV, STDIN).
canary='CANARY_NON_SECRET'; export canary; just() { printf 'ARGV:%s\n' "$*"; grep -q -- "$canary" && printf 'STDIN=RECU\n' || printf 'STDIN=ABSENT\n'; }; export -f just
cmd="$(sed -n 's/.*`\(read -rs NEW_MA_TOKEN[^`]*\)`.*/\1/p' "$root/docs/runbooks/music-assistant-reconcile.md")"
tmp="$(mktemp -d)"; mkdir -p "$tmp/homelab-infra" "$tmp/wd"; trap 'rm -rf "$tmp"' EXIT
out="$(cd "$tmp/wd" && printf '%s\n' "$canary" | bash -c "$cmd" 2>&1)" || fail "la commande de patch du runbook echoue"
grep -q 'STDIN=RECU' <<<"$out" || fail "le Secret ne recoit pas la valeur saisie"
if grep -q 'NEW_MA_TOKEN' <<<"$out"; then fail "le Secret recoit le nom de la variable"; fi
if grep '^ARGV:' <<<"$out" | grep -q -- "$canary"; then fail "la valeur saisie est dans les arguments du processus"; fi
(export tmp; curl() { cat >"$tmp/stdin"; printf '%s\n' "$*" >"$tmp/argv"; printf '{"role":"admin","username":"svc-ma-reconcile"}\n200'; }; export -f curl; APP_MA_RECONCILE_TOKEN="$canary" bash "$root/scripts/ma-admin-token-check.sh" >/dev/null) && grep -q -- "$canary" "$tmp/stdin" && ! grep -q -- "$canary" "$tmp/argv" || fail "le jeton ne passe pas par la seule entree standard de curl"

echo "TOKEN_DEADLINES_TEST=PASS fixtures=11 commandes_live=1 rotation=0"
