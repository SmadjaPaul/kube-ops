#!/usr/bin/env bash
# PRD-149 : joue les scenarios WOPI sur la recette e2e-lasuite, depuis un poste de confiance.
# Les secrets restent en memoire : mots de passe lus dans Doppler (cluster/prd) et dans le
# cluster, cle de preuve servie par un tube nomme. Le processus de test ne recoit qu'eux
# (ni KUBECONFIG, ni jeton Doppler). La recette est demarree puis remise a zero ; rien n'est
# supprime. Les scenarios laissent des fichiers temoins wopi-prd149.txt dans le Drive de recette.
#
# Usage, depuis homelab-infra :
#   doppler run --project infrastructure --config prd -- \
#     bash scripts/kube-access.sh exec -- bash <kube-ops>/scripts/lasuite-wopi-e2e.sh
# Option : WOPI_TEST_RESTORE_ITEM_ID et WOPI_TEST_RESTORE_SHA256 (document restaure, partage
# avec e2e-user) ; sans eux les deux scenarios WOPI_RESTORE sont ignores (PARTIAL, code 3).
set -euo pipefail

NS=e2e-lasuite
DB=e2e-lasuite-drive-db
DEPLOYS=(e2e-lasuite-valkey e2e-lasuite-media e2e-personal-office e2e-personal-drive-backend
  e2e-personal-drive-backend-celery-default e2e-personal-drive-frontend)
E2E_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../tests/e2e" && pwd)
NODE_BIN=$(dirname "$(command -v node)")
BROWSERS=${PLAYWRIGHT_BROWSERS_PATH:-$HOME/Library/Caches/ms-playwright}

[ "$(kubectl get namespace "$NS" -o 'jsonpath={.metadata.labels.kube-ops\.dev/environment}')" = e2e ] ||
  { echo "lasuite-wopi-e2e: namespace $NS absent ou non marque e2e" >&2; exit 2; }

tmp=$(mktemp -d)
writer=
started=()
woke_db=
cleanup() {
  local rc=$? failed=0
  # Un second Ctrl-C ne doit pas interrompre la remise a zero.
  trap '' INT TERM HUP
  set +e
  [ -z "$writer" ] || kill "$writer" 2>/dev/null || true
  for d in ${started[@]+"${started[@]}"}; do
    kubectl scale -n "$NS" "deployment/$d" --replicas=0 ||
      { echo "lasuite-wopi-e2e: a remettre a zero a la main : $d" >&2; failed=1; }
  done
  [ -z "$woke_db" ] || kubectl annotate -n "$NS" "cluster/$DB" --overwrite cnpg.io/hibernation=on ||
    { echo "lasuite-wopi-e2e: a remettre en hibernation a la main : $DB" >&2; failed=1; }
  rm -rf "$tmp"
  [ "$failed" = 0 ] || rc=1
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# Vide l'environnement herite, puis n'exporte que ce que Node doit voir.
clean_env() {
  local v
  for v in $(compgen -e); do unset "$v"; done
  export PATH="$NODE_BIN:/usr/bin:/bin" HOME="$tmp" PLAYWRIGHT_BROWSERS_PATH="$BROWSERS"
}
(cd "$E2E_DIR" && clean_env && npm ci --ignore-scripts --no-audit --no-fund && npx playwright install chromium)

secret() { kubectl get secret -n "$NS" "$1" -o "jsonpath={.data.$2}" | base64 -d; }
pass_a=$(doppler secrets get APP_E2E_USER_PASSWORD --plain --project cluster --config prd)
pass_b=$(doppler secrets get APP_E2E_SECOND_USER_PASSWORD --plain --project cluster --config prd)
admin_user=$(secret e2e-lasuite-office-admin username)
admin_pass=$(secret e2e-lasuite-office-admin password)
proof=$(secret e2e-lasuite-office-proof proof_key)
for value in "$pass_a" "$pass_b" "$admin_user" "$admin_pass" "$proof"; do
  [ -n "$value" ] || { echo "lasuite-wopi-e2e: secret vide" >&2; exit 2; }
done

# La base Drive de la recette est en hibernation (PRD-52) : la reveiller, puis la rendormir.
if [ "$(kubectl get -n "$NS" "cluster/$DB" -o 'jsonpath={.metadata.annotations.cnpg\.io/hibernation}')" = on ]; then
  woke_db=1
  kubectl annotate -n "$NS" "cluster/$DB" --overwrite cnpg.io/hibernation=off
fi
kubectl wait -n "$NS" "cluster/$DB" --for=jsonpath='{.status.readyInstances}'=1 --timeout=5m
for d in "${DEPLOYS[@]}"; do
  if [ "$(kubectl get -n "$NS" "deployment/$d" -o 'jsonpath={.spec.replicas}')" = 0 ]; then
    started+=("$d")
    kubectl scale -n "$NS" "deployment/$d" --replicas=1
  fi
done
for d in "${DEPLOYS[@]}"; do kubectl rollout status -n "$NS" "deployment/$d" --timeout=5m; done
# Le cache Valkey est ephemere : Drive doit relire la discovery Collabora (tache Celery).
kubectl exec -n "$NS" deployment/e2e-personal-drive-backend -- python manage.py trigger_wopi_configuration
sleep "${WOPI_WARMUP_SECONDS:-30}"

mkfifo -m 600 "$tmp/proof"
(while :; do
  printf '%s\n' "$proof" >"$tmp/proof"
  sleep 1
done) &
writer=$!

# Les journaux Playwright citent les valeurs saisies et les en-tetes : masquage avant affichage.
redact() {
  local line
  shopt -s nocasematch
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line//"$pass_a"/***}
    line=${line//"$pass_b"/***}
    line=${line//"$admin_pass"/***}
    if [[ $line =~ (cookie|authorization|x-csrftoken|x-wopi-proof):|access_token|x-amz-(signature|credential|security-token)|bearer\ |basic\  ]]; then
      line='[ligne masquee]'
    fi
    printf '%s\n' "$line" | tee -a "$tmp/run.log"
  done
}

status=0
(
  cd "$E2E_DIR"
  restore_id=${WOPI_TEST_RESTORE_ITEM_ID:-}
  restore_sha=${WOPI_TEST_RESTORE_SHA256:-}
  clean_env
  export DRIVE_URL=https://drive-e2e.smadja.dev OFFICE_URL=https://office-e2e.smadja.dev
  export E2E_PASSWORD="$pass_a" E2E_USER_B_PASSWORD="$pass_b"
  export WOPI_ADMIN_USERNAME="$admin_user" WOPI_ADMIN_PASSWORD="$admin_pass"
  export WOPI_PROOF_KEY_FILE="$tmp/proof"
  export WOPI_TEST_RESTORE_ITEM_ID="$restore_id" WOPI_TEST_RESTORE_SHA256="$restore_sha"
  # list seul : aucun rapport JUnit/JSON ni capture n'est garde sur disque.
  exec npx playwright test lasuite-wopi.spec.ts --reporter=list --output="$tmp/artifacts"
) 2>&1 | redact || status=$?

if [ "$status" -ne 0 ]; then
  echo "LASUITE_WOPI_E2E=FAIL"
  exit 1
fi
if grep -Eq '^ *[0-9]+ skipped' "$tmp/run.log"; then
  echo "LASUITE_WOPI_E2E=PARTIAL (scenarios ignores)"
  exit 3
fi
echo "LASUITE_WOPI_E2E=PASS"
