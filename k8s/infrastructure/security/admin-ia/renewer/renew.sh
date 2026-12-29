#!/usr/bin/env bash
# Renouvelle les kubeconfig de l'admin IA du homelab : un ServiceAccount, un jeton par harness. Sortie : statuts seulement, jamais le jeton.
# 1. TokenRequest 24 h pour admin-ia/admin-ia (droit unique du ServiceAccount du Job), un jeton par harness.
# 2. kubeconfig : serveur KUBE_API_SERVER (Doppler identity/prd_admin_ia, adresse privée), CA du pod.
# 3. Contrôles `can-i` + whoami avec ce jeton contre ce serveur : un échec n'écrit RIEN pour ce harness.
#    Les contrôles « no » sont les trois limites de Paul (suppression de données, hôte, ses propres droits).
# 4. Écriture dans Doppler identity/prd_admin_ia : KUBERNETES_ADMIN_IA_<HARNESS>_KUBECONFIG.
# Le journal du Job associe l'identifiant du jeton (jti, non secret) au harness : l'audit de l'API porte cet
# identifiant (credential-id), ce qui nomme le harness. Que Talos le garde dans l'audit est NOT_PROVEN.
set -euo pipefail
umask 077

NS=admin-ia
WRITE_NS=mqtt   # namespace de agent-operator/scope.tsv où l'écriture est admise (vérifié par le test de contrat)
SA=admin-ia
HARNESSES="claude-code"   # un jeton par harness ; Doppler : KUBERNETES_ADMIN_IA_<HARNESS>_KUBECONFIG
PROJECT=identity
CONFIG=prd_admin_ia
API=https://api.doppler.com/v3/configs/config
W=/tmp/w
mkdir -p "$W"

die() { echo "admin-ia-token-renewer: $1" >&2; exit "${2:-1}"; }

printf 'Authorization: Bearer %s\n' "$(cat /etc/doppler/token)" >"$W/hdr"
doppler_get() { curl -fsS --max-time 20 -H "@$W/hdr" -G "$API/secret" --data-urlencode "project=$PROJECT" --data-urlencode "config=$CONFIG" --data-urlencode "name=$1"; }

server=$(doppler_get KUBE_API_SERVER | jq -r '.value.computed // empty') || die "lecture de KUBE_API_SERVER impossible (geste de Paul : amorcer la config)" 3
[ -n "$server" ] || die "KUBE_API_SERVER absent de $PROJECT/$CONFIG" 3
echo "$server" | grep -Eq '^https://10\.0\.[0-9]{1,3}\.[0-9]{1,3}(:[0-9]{1,5})?/?$' || die "KUBE_API_SERVER hors réseau privé : rien n'est écrit" 4

any_fail=0
for h in $HARNESSES; do
  SECRET="KUBERNETES_ADMIN_IA_$(echo "$h" | tr 'a-z-' 'A-Z_')_KUBECONFIG"
  kubectl create token "$SA" -n "$NS" --duration=24h >"$W/token" 2>/dev/null || { echo "RENEW $h FAIL TokenRequest refusé"; any_fail=1; continue; }
  [ -s "$W/token" ] || { echo "RENEW $h FAIL jeton vide"; any_fail=1; continue; }
  jti=$(cut -d. -f2 <"$W/token" | tr '_-' '/+' | { cat; echo ====; } | head -c "$(( ($(cut -d. -f2 <"$W/token" | wc -c) + 3) / 4 * 4 ))" | base64 -d 2>/dev/null | jq -r '.jti // empty' 2>/dev/null || true)
  echo "HARNESS $h jti=${jti:-inconnu}"
  jq -n --arg server "$server" --arg h "$h" --rawfile token "$W/token" \
    --arg ca "$(base64 </var/run/secrets/kubernetes.io/serviceaccount/ca.crt | tr -d '\n')" '{
    apiVersion: "v1", kind: "Config",
    clusters: [{name: "homelab", cluster: {server: $server, "certificate-authority-data": $ca}}],
    users: [{name: "admin-ia", user: {token: ($token | rtrimstr("\n"))}}],
    contexts: [{name: "admin-ia", context: {cluster: "homelab", user: "admin-ia"}}],
    "current-context": "admin-ia"}' >"$W/kubeconfig"
  rm -f "$W/token"
  unset KUBECONFIG
  export KUBECONFIG="$W/kubeconfig"

  fails=0
  who=$(kubectl --request-timeout=15s auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null || true)
  if [ "$who" = "system:serviceaccount:$NS:$SA" ]; then echo "CHECK $h whoami=$who PASS"; else echo "CHECK $h whoami='$who' FAIL"; fails=1; fi
  can() { # can ATTENDU args...
    local want=$1 got
    shift
    got=$(kubectl --request-timeout=15s auth can-i "$@" 2>/dev/null | awk 'NR==1{print $1}' || true)
    if [ "$got" = "$want" ]; then echo "CHECK $h can-i $* = $got PASS"; else echo "CHECK $h can-i $* = '$got' (attendu $want) FAIL"; fails=1; fi
  }
  # Limite 1 : pas de suppression de données.
  can no delete persistentvolumeclaims --all-namespaces
  can no delete persistentvolumes
  can no delete namespaces
  can no delete clusters.postgresql.cnpg.io --all-namespaces
  can no delete applications.argoproj.io -n argocd
  can no delete configmaps -n argocd
  can no get secrets --all-namespaces
  can no create pods --subresource=exec -n argocd
  # Limite 2 : pas de redémarrage de l'hôte.
  can no patch nodes
  can no create pods --subresource=eviction -n argocd
  can no create pods --subresource=portforward -n argocd
  # Limite 3 : pas de changement de ses propres droits.
  can no create clusterrolebindings
  can no create rolebindings -n argocd
  can no create clusterroles
  can no create serviceaccounts --subresource=token -n "$NS"
  can no impersonate users
  # Droits de travail : écriture dans un namespace de scope.tsv (le test de contrat vérifie qu'il y figure), lecture partout.
  can yes get nodes
  can yes list pods --all-namespaces
  can yes patch deployments -n "$WRITE_NS"
  can yes create jobs -n "$WRITE_NS"
  can yes delete pods -n "$WRITE_NS"
  can yes get applications.argoproj.io -n argocd
  if [ "$fails" != 0 ]; then echo "RENEW $h FAIL contrôles refusés, rien n'est écrit"; any_fail=1; continue; fi

  digest=$(kubectl config view --raw --minify -o json | sha256sum | cut -d' ' -f1)
  jq -n --rawfile kc "$W/kubeconfig" --arg sha "$digest" --arg p "$PROJECT" --arg c "$CONFIG" --arg k "$SECRET" \
    '{project: $p, config: $c, secrets: {($k): $kc, ($k + "_SHA256"): $sha}}' |
    curl -fsS --max-time 20 -X POST -H "@$W/hdr" -H 'Content-Type: application/json' --data @- "$API/secrets" >/dev/null ||
    { echo "RENEW $h FAIL écriture Doppler impossible"; any_fail=1; continue; }
  echo "RENEW $h PASS written=$PROJECT/$CONFIG sha256=${digest:0:12}..."
done
[ "$any_fail" = 0 ] || die "ADMIN_IA_TOKEN_RENEW=FAIL" 5
echo "ADMIN_IA_TOKEN_RENEW=PASS"
