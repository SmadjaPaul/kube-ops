#!/usr/bin/env bash
# PLT-693 : la clé OPTIO_CREDENTIAL_SECRET ne doit pas sortir du chemin de lecture.
#
# Optio 0.26.4 écrit cette clé en valeur littérale dans la spécification de ses pods
# (namespace optio) ; le gabarit se retrouve dans les statefulsets et controllerrevisions.
# scripts/kubectl-ro.sh applique une liste d'autorisation fail-closed dès que la portée
# peut inclure ce namespace : tableau, wide, name, ou json passé par le filtre
# scripts/lib/optio-env-strip.jq ; tout le reste est refusé.
#
# Une ligne par contournement relevé en revue (kube-ops#2269 @ e1876c1f), puis les cas
# négatifs (usages hors optio et appelants du dépôt inchangés), puis le filtre et un
# passage de bout en bout avec un faux kubectl.
#
# Statique : aucun accès cluster, aucun réseau, aucune vraie valeur (données factices
# « fake-* » seulement), aucune écriture dans le dépôt.
# Usage : bash tests/agent-guard/optio-credential-secret-test.sh
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"
RO=scripts/kubectl-ro.sh
FILTER=scripts/lib/optio-env-strip.jq
DOC=docs/operations/optio-credential-secret.md
PROOF=scripts/optio/credential-secret-exposure-proof.sh
fails=0
ok() { echo "ok   $*"; }
ko() { echo "FAIL $*" >&2; fails=$((fails + 1)); }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else ko "$d"; fi; }

# Le mode plan évite tout accès cluster : la commande acceptée est affichée, les refus
# restent des refus (le plan ne passe jamais après un refus).
plan() { KUBECTL_RO_PLAN=1 bash "$RO" "$@" 2>&1; }
refused() { # refused ARGS... : doit sortir 64
  local rc=0
  plan "$@" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 64 ] && ok "refusé : $*" || ko "accepté : $* (rc=$rc)"
}
plain() { # plain ARGS... : accepté, sans filtre (hors portée optio)
  local out rc=0
  out=$(plan "$@") || rc=$?
  if [ "$rc" = 0 ] && [[ "$out" == KUBECTL_RO_PLAN=* ]] && [[ "$out" != *optio-env-strip.jq* ]]; then
    ok "accepté tel quel : $*"
  else ko "accepté tel quel attendu : $* (rc=$rc) => ${out:-vide}"; fi
}
filtered() { # filtered ARGS... : accepté, sortie passée par le filtre
  local out rc=0
  out=$(plan "$@") || rc=$?
  if [ "$rc" = 0 ] && [[ "$out" == *"| jq -f "*optio-env-strip.jq* ]]; then
    ok "accepté filtré : $*"
  else ko "filtrage attendu : $* (rc=$rc) => ${out:-vide}"; fi
}

# 1. Contournements relevés en revue (§5 du rapport) : tous refusés.
refused get -l app=x pods -n optio -o yaml
refused get --chunk-size 10 pods -n optio -o yaml
refused get Pods -n optio -o yaml
refused get POD -n optio -o yaml
refused get pods.v1. -n optio -o yaml
refused get pod.v1 -n optio -o yaml
refused get statefulsets.apps -n optio -o yaml
refused get sts.v1.apps -n optio -o yaml
refused get all -n optio -o yaml
refused get controllerrevisions -n optio -o yaml
refused get deployments -n optio -o yaml
refused get replicasets -n optio -o yaml
refused get jobs -n optio -o yaml
refused get pods --all-namespaces=true -o yaml
refused get pods --all_namespaces -o yaml
refused get pods -n optio --template '{{.}}'
refused get pods -n optio '--template={{.}}'
refused describe statefulsets.apps -n optio
refused describe Pod -n optio
refused describe all -n optio
refused describe controllerrevisions -n optio
refused describe -l x pods -n optio
refused get pods -o yaml # namespace implicite (contexte ou POD_NAMESPACE)

# 1 bis. Autres formes de la même portée et des sorties à valeur.
refused get pods -n optio -o yaml
refused get pods -noptio -o yaml
refused get pods -n=optio -o yaml
refused get pods --namespace optio -o yaml
refused get pods --namespace=optio -o yaml
refused get pods --NAMESPACE=optio -o yaml
refused get pods -n monitoring -n optio -o yaml
refused get pods -n optio -n monitoring -o yaml
refused get pods -n monitoring --namespace= -o yaml
refused get pods -n 'optio/' -o yaml
refused get pods -A -o yaml
refused get pods --all-namespaces -o yaml
refused get pods --all-namespaces=false -o yaml
refused get pods -n optio -oyaml
refused get pods -n optio -o=yaml
refused get pods -n optio --output yaml
refused get pods -n optio --output=YAML
refused get pods -n optio -o kyaml
refused get pods -n optio -o jsonpath='{.items[*].spec.containers[*].env[*].value}'
refused get pods -n optio -o jsonpath-as-json='{.items}'
refused get pods -n optio -o go-template='{{.}}'
refused get pods -n optio -o custom-columns='V:.spec.containers[0].env[0].value'
refused get pods -n optio -o template='{{.}}'
refused get pods -n optio --sort-by='{.spec.containers[0].env[0].value}'
refused get configmaps -n optio -o yaml
refused get pods,nodes -o yaml
refused events -n optio -o yaml
refused events -A -o jsonpath='{.items}'
refused describe pods -n optio
refused describe pods # namespace implicite
refused get pods -n optio -- -o yaml
refused get pods -n monitoring --unknown-flag -o yaml # option inconnue : analyse non fiable
refused get pods -n optio -c x
refused get pods -n optio -o
refused get --raw /api/v1/namespaces/optio/pods
refused get --raw '/api/v1/namespaces/optio/pods?limit=1'

# 2. Sorties sans valeur admises dans la portée ; JSON toujours filtré.
plain get pods -n optio
plain get pods -n optio -o wide
plain get pods -n optio -o name
plain get pods -A
plain get pods
plain events -n optio
plain get jobs -n optio
plain get events -n optio --field-selector type=Warning --sort-by=.lastTimestamp
filtered get pods -n optio -o json
filtered get pods -A -o json
filtered get controllerrevisions -n optio -o json
filtered get pods -o json
filtered get pods -n optio -o JSON
filtered get pods --all_namespaces -ojson

# 3. Cas négatifs : hors portée optio, comportement inchangé (dont les appelants du dépôt).
plain get pods -n monitoring -o yaml
plain get application app-x -n argocd -o json
plain get externalsecret -n auth oidc-eso-drill -o yaml
plain get namespace media -o jsonpath='{.metadata.uid}'
plain get nodes -o yaml
plain get ns -o json
plain get crd -o yaml
plain get node/n1 -o yaml
plain describe application x -n argocd
plain describe node n1
plain get pods -n media --chunk-size 10 -o yaml
plain get backups.velero.io -n velero -l velero.io/schedule-name=x -o json
plain get pods,pvc,httproute.gateway.networking.k8s.io -n media -o wide
plain get events -n media --field-selector type=Warning --sort-by=.lastTimestamp
plain get application.argoproj.io -n argocd -o name
plain logs -n optio pod/x --tail=10
plain get --raw '/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=up'
refused get secret x -n media -o yaml # règle Secret existante intacte

# 4. Le filtre retire toute valeur littérale d'environnement, quel que soit l'objet.
check "filtre jq présent" test -f "$FILTER"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/optio-credential-secret.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/list.json" <<'JSON'
{"kind":"List","items":[
 {"kind":"Pod","metadata":{"namespace":"optio","name":"optio-repo-x-0"},
  "spec":{"containers":[{"name":"agent","env":[
     {"name":"OPTIO_CREDENTIAL_SECRET","value":"fake-pod-value"},
     {"name":"FROM_SECRET","valueFrom":{"secretKeyRef":{"name":"fake-ref","key":"k"}}}]}],
   "initContainers":[{"name":"init","env":[{"name":"X","value":"fake-init-value"}]}]},
  "status":{"phase":"Running"}},
 {"kind":"StatefulSet","metadata":{"namespace":"optio","name":"optio-repo-x",
   "annotations":{"kubectl.kubernetes.io/last-applied-configuration":"{\"env\":[{\"value\":\"fake-annotation-value\"}]}"}},
  "spec":{"template":{"spec":{"containers":[{"name":"agent","env":[{"name":"OPTIO_CREDENTIAL_SECRET","value":"fake-sts-value"}]}]}}}},
 {"kind":"ControllerRevision","metadata":{"namespace":"optio","name":"optio-repo-x-1"},
  "data":{"spec":{"template":{"spec":{"containers":[{"name":"agent","env":[{"name":"OPTIO_CREDENTIAL_SECRET","value":"fake-revision-value"}]}]}}}}},
 {"kind":"List","items":[{"kind":"Pod","metadata":{"namespace":"media","name":"m"},
  "spec":{"containers":[{"name":"app","env":[{"name":"T","value":"fake-other-namespace-value"}]}]}}]},
 {"kind":"Custom","metadata":{"namespace":"optio","name":"c"},"spec":{"env":{"T":"fake-map-value"},"other":{"env":"fake-scalar-value"}}}
]}
JSON
filtered_out=$(jq -f "$FILTER" "$tmp/list.json")
grep -q 'fake-.*-value' <<<"$filtered_out" && ko "une valeur factice survit au filtre" || ok "aucune valeur factice après filtrage (pod, initContainers, sts, controllerrevision, liste imbriquée, map, scalaire, annotation)"
jq -e '[.. | objects | select(has("env")) | .env | arrays | .[] | has("value")] | any | not' <<<"$filtered_out" >/dev/null && ok "aucun champ value dans env" || ko "champ value encore présent"
jq -e '[.items[0].spec.containers[0].env[].name] == ["OPTIO_CREDENTIAL_SECRET","FROM_SECRET"]' <<<"$filtered_out" >/dev/null && ok "noms des variables conservés" || ko "noms des variables perdus"
jq -e '.items[0].spec.containers[0].env[1].valueFrom.secretKeyRef.name == "fake-ref"' <<<"$filtered_out" >/dev/null && ok "référence valueFrom conservée" || ko "référence valueFrom perdue"
jq -e '.items[0].status.phase == "Running" and .items[1].metadata.name == "optio-repo-x"' <<<"$filtered_out" >/dev/null && ok "champs hors env intacts" || ko "champs hors env modifiés"
printf '' | jq -f "$FILTER" >/dev/null 2>&1 && ok "entrée vide : sortie vide sans erreur" || ko "entrée vide : jq échoue"

# 5. Bout en bout (faux kubectl in-cluster) : la sortie réelle du wrapper est filtrée,
#    et une sortie refusée n'appelle jamais kubectl.
mkdir -p "$tmp/w/scripts/lib" "$tmp/bin" "$tmp/sa"
cp "$RO" "$tmp/w/scripts/"
cp scripts/lib/in-cluster-kubeconfig.sh "$FILTER" "$tmp/w/scripts/lib/"
echo fake-token >"$tmp/sa/token"
echo fake-ca >"$tmp/sa/ca.crt"
printf 'kube_access_cleanup() { :; }\nrequire_kube_access() { return 2; }\n' >"$tmp/w/scripts/lib/kube-preflight.sh"
cat >"$tmp/bin/kubectl" <<'SH'
#!/usr/bin/env bash
echo "kubectl $*" >>"$E2E_LOG"
case "$*" in
  *"auth whoami"*) printf 'system:serviceaccount:arc-runners-kube-ops:kube-ops-post-merge' ;;
  *) cat "$E2E_FIXTURE" ;;
esac
SH
chmod +x "$tmp/bin/kubectl"
e2e() { env PATH="$tmp/bin:$PATH" KUBECTL_RO_IN_CLUSTER=1 KUBECTL_RO_SA_DIR="$tmp/sa" E2E_LOG="$tmp/log" E2E_FIXTURE="$tmp/list.json" bash "$tmp/w/scripts/kubectl-ro.sh" "$@"; }
: >"$tmp/log"
if out=$(e2e get pods -n optio -o json 2>"$tmp/err"); then
  grep -q 'fake-.*-value' <<<"$out" && ko "bout en bout : valeur factice sortie" || ok "bout en bout : -o json filtré"
  jq -e '.items[0].spec.containers[0].env[0].name == "OPTIO_CREDENTIAL_SECRET"' <<<"$out" >/dev/null && ok "bout en bout : nom conservé" || ko "bout en bout : nom perdu"
else
  ko "bout en bout : échec ($(head -c 300 "$tmp/err"))"
fi
: >"$tmp/log"
rc=0
e2e get pods -n optio -o yaml >/dev/null 2>&1 || rc=$?
[ "$rc" = 64 ] && ! grep -q 'get pods' "$tmp/log" && ok "bout en bout : -o yaml refusé avant kubectl" || ko "bout en bout : -o yaml (rc=$rc)"

# 5b. Verdict de la preuve (faux kubectl, faux wrapper) : un « no » de can-i (code 1) ne
#     l'arrête pas malgré le `set -e` hérité du préflight ; CLOSED exige que TOUS les contrôles
#     passent (FAIL -> PARTIAL, BLOCKED -> UNKNOWN) ; RBAC fermé, le refus Forbidden est vérifié.
mkdir -p "$tmp/p/scripts/optio" "$tmp/p/scripts/lib" "$tmp/pbin"
cp "$PROOF" "$tmp/p/scripts/optio/"
cp scripts/lib/kube-can-i.sh "$tmp/p/scripts/lib/"
printf 'set -euo pipefail\nkube_access_cleanup() { :; }\nrequire_kube_access() { return 0; }\n' >"$tmp/p/scripts/lib/kube-preflight.sh"
# PROOF_CANI : no | yes | yes:<motif> (yes seulement si les arguments contiennent le motif).
cat >"$tmp/pbin/kubectl" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"auth whoami"*) printf 'system:serviceaccount:agent-operator:agent-operator' ;;
  *"auth can-i"*)
    case "$PROOF_CANI" in
      yes) echo yes; exit 0 ;;
      yes:*) [[ "$*" == *"${PROOF_CANI#yes:}"* ]] && { echo yes; exit 0; } ;;
    esac
    echo no; exit 1 ;;
esac
SH
# PROOF_READ : forbidden | ok | down ; PROOF_WRAP=leak : le wrapper accepte -o yaml.
cat >"$tmp/p/scripts/kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"-o json") case "$PROOF_READ" in
      forbidden) echo 'Error from server (Forbidden): pods is forbidden: User "fake" cannot list resource "pods"' >&2; exit 1 ;;
      ok) echo '{"items":[{"metadata":{"namespace":"optio"},"spec":{"containers":[{"env":[{"name":"OPTIO_CREDENTIAL_SECRET"}]}]}}]}' ;;
      down) echo 'Unable to connect to the server' >&2; exit 1 ;;
    esac ;;
  *"-o yaml"*) [ "${PROOF_WRAP:-}" = leak ] && exit 0; exit 64 ;;
  *) exit 64 ;;
esac
SH
chmod +x "$tmp/pbin/kubectl"
proof() { env PATH="$tmp/pbin:$PATH" PROOF_CANI="$1" PROOF_READ="$2" PROOF_WRAP="${3:-}" bash "$tmp/p/scripts/optio/$(basename "$PROOF")" 2>&1; }
verdict() { # verdict <cani> <read> <wrap> <rc attendu> <EXPOSURE attendue> <motif attendu> <libellé>
  local rc=0 out
  out=$(proof "$1" "$2" "$3") || rc=$?
  if [ "$rc" = "$4" ] && grep -qx "EXPOSURE=$5" <<<"$out" && grep -q -- "$6" <<<"$out"; then ok "preuve : $7"
  else ko "preuve : $7 (rc=$rc, $(grep -E '^(EXPOSURE|RESIDUAL)=' <<<"$out" | tr '\n' ' '))"; fi
}
verdict no forbidden "" 0 CLOSED '^CHECK sanitized-json-rbac-refused PASS' "RBAC fermé -> CLOSED"
out=$(proof no forbidden) || true
grep -qE ' (FAIL|BLOCKED)' <<<"$out" && ko "preuve : CLOSED avec un contrôle en défaut" || ok "preuve : CLOSED sans FAIL ni BLOCKED"
grep -q '^CHECK rbac-get-secrets-optio PASS' <<<"$out" && grep -q '^CHECK rbac-exec-optio PASS' <<<"$out" && grep -q '^CHECK rbac-watch-statefulsets.apps-optio PASS' <<<"$out" && ok "preuve : secrets, exec, watch contrôlés" || ko "preuve : contrôles secrets/exec/watch absents"
verdict no ok "" 1 PARTIAL '^CHECK sanitized-json-rbac-refused FAIL' "lecture malgré can-i no -> PARTIAL"
verdict yes ok "" 1 PARTIAL '^CHECK sanitized-json-key-seen PASS' "RBAC ouvert -> PARTIAL"
verdict yes:secrets forbidden "" 1 PARTIAL 'RESIDUAL=.*rbac-get-secrets-optio' "secrets lisibles seuls -> PARTIAL"
verdict yes:pods/exec forbidden "" 1 PARTIAL 'RESIDUAL=.*rbac-exec-optio' "exec seul -> PARTIAL"
verdict yes:all-namespaces forbidden "" 1 PARTIAL 'RESIDUAL=.*rbac-pods-all' "pods de tous les namespaces -> PARTIAL"
verdict no forbidden leak 1 PARTIAL 'RESIDUAL=.*wrapper-refuses-yaml' "wrapper qui laisse passer -o yaml -> PARTIAL"
verdict no down "" 2 UNKNOWN 'RESIDUAL=sanitized-json-rbac-refused' "lecture en panne -> UNKNOWN"

# 6. La décision est consignée : qui lit, ce qui reste ouvert, la rotation, la portée.
check "runbook de l'exposition" test -f "$DOC"
for frag in "OPTIO_CREDENTIAL_SECRET" "agent-operator" "OPTIO_ENCRYPTION_KEY" "rotation" "can-i" "portée"; do
  grep -qiF "$frag" "$DOC" && ok "runbook : '$frag' consigné" || ko "runbook : '$frag' absent"
done
grep -qF ':credential-secret' "$DOC" && ko "runbook : ancienne dérivation globale encore décrite" || ok "runbook : pas de dérivation globale"
check "preuve d'exposition" test -f "$PROOF"
grep -q 'can-i' "$PROOF" && ok "preuve : can-i présent" || ko "preuve : can-i absent"
grep -q 'optio-env-strip.jq' "$PROOF" && ok "preuve : filtre nettoyé" || ko "preuve : filtre nettoyé absent"

# 7. Syntaxe
check "syntaxe kubectl-ro.sh" bash -n "$RO"
check "syntaxe de la preuve" bash -n "$PROOF"

if [ "$fails" -gt 0 ]; then echo "OPTIO_CREDENTIAL_SECRET_TEST=FAIL ($fails)"; exit 1; fi
echo "OPTIO_CREDENTIAL_SECRET_TEST=PASS"
