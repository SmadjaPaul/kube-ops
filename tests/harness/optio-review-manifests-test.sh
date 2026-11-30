#!/usr/bin/env bash
# PLT-676 : manifestes dormants de l'option B (k8s/optional/factory-review), hors réseau.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$repo_root/k8s/optional/factory-review"
for tool in kustomize yq jq; do
  command -v "$tool" >/dev/null || { echo "OPTIO_REVIEW_MANIFESTS=BLOCKED reason=${tool}_required"; exit 2; }
done
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_REVIEW_MANIFESTS=FAIL $*" >&2; exit 1; }
cases=0
for list in check-bash-tests.list check-bash-tests-ci.list; do
  grep -qx 'tests/harness/optio-review-manifests-test.sh' "$repo_root/scripts/$list" || fail "reason=not_listed list=$list"
done

kustomize build "$dir" | yq -o=json eval-all '[.]' - >"$tmp/all.json"
has() { jq -e "$1" "$tmp/all.json" >/dev/null || fail "case=$2"; cases=$((cases + 1)); }

# Dormant : aucun fichier YAML ou JSON du dépôt, hors ce dossier, ne référence le dossier, même par un
# échappement YAML ou un glob. Chaque fichier est décodé (yq), docs/ compris ; chaque chaîne décodée est jugée :
#   - elle contient « factory-review » : refus, sauf les deux valeurs d'exclusion de la politique clusterwide
#     et, dans la passerelle (lot 4), deux chaînes exactes à des champs précis seulement (gateway_field_only) :
#     `llm-factory-review` comme nom de la source de la clé (générateur, ExternalSecret, Role, envFrom) et
#     `factory-review` comme namespace de la règle d'entrée. Ailleurs dans ces fichiers (un ApplicationSet,
#     une autre clé), la chaîne reste refusée ;
#   - dans une Application ou un ApplicationSet (seuls à accepter des globs de chemins), elle contient un
#     caractère de glob et son motif couvre k8s/optional/factory-review : refus.
# Un fichier illisible (ni kustomize ni Argo ne peuvent le lire) est jugé sur son texte brut.
# gateway_field_only <fichier> <chaîne> : vrai si chaque occurrence exacte de la chaîne dans le fichier
# est à un champ admis du lot 4 (comptage de toutes les occurrences contre celles des champs admis).
gateway_field_only() {
  local file=$1 str=$2 allowed
  case "$file:$str" in
    */agentgateway/review-llm-key.yaml:llm-factory-review)
      allowed='(select(.kind == "Password") | .metadata.name),
        (select(.kind == "ExternalSecret") | .metadata.name, .spec.target.name,
          .spec.dataFrom[].sourceRef.generatorRef.name)' ;;
    */agentgateway/eso-k8s-reader-rbac.yaml:llm-factory-review)
      allowed='select(.kind == "Role") | .rules[].resourceNames[]' ;;
    */agentgateway/resources.yaml:llm-factory-review)
      allowed='select(.kind == "Deployment") | .spec.template.spec.containers[].envFrom[].secretRef.name' ;;
    */agentgateway/resources.yaml:factory-review)
      allowed='select(.kind == "CiliumNetworkPolicy") | .spec.ingress[].fromEndpoints[].matchLabels["k8s:io.kubernetes.pod.namespace"]' ;;
    *) return 1 ;;
  esac
  local all ok
  all=$(S="$str" yq eval-all '[.. | select(tag == "!!str" and . == strenv(S))] | length' "$file" | awk '{n += $1} END {print n + 0}')
  ok=$(S="$str" yq eval-all "[$allowed | select(. == strenv(S))] | length" "$file" 2>/dev/null | awk '{n += $1} END {print n + 0}')
  [ "$all" -gt 0 ] && [ "$all" = "$ok" ]
}
# shellcheck disable=SC2016  # script de sh -c : ses variables s'étendent dans sh, pas ici
dormant_scan() { # dormant_scan <racine> : écrit les références trouvées
  local root=$1
  (cd "$1" && find . -path ./.git -prune -o -path ./node_modules -prune -o -path ./k8s/optional/factory-review -prune \
    -o \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) -type f -print0 |
    xargs -0 -n 200 sh -c '
      for f; do
        case "$f" in
          *.json) out=$(jq -c "(.kind? // \"\") as \$k | .. | strings | {k: \$k, v: .}" "$f" 2>/dev/null) ;;
          *) out=$(yq -o=json -I0 "(.kind // \"\") as \$k | .. | select(tag == \"!!str\") | {\"k\": \$k, \"v\": .}" "$f" 2>/dev/null) ;;
        esac && parsed=1 || parsed=0
        if [ "$parsed" = 1 ]; then
          printf "%s\n" "$out" | sed "s|^|$f\t|"
        elif grep -q factory-review "$f"; then printf "%s\tUNPARSED\n" "$f"; fi
      done' sh) |
  # Seules les chaînes candidates (nom du dossier ou caractère de glob) sont décodées une à une.
  grep -E 'factory-review|UNPARSED|"k":"(ApplicationSet|Application)".*[*?[]' |
  while IFS=$'\t' read -r file value; do
    [ "$value" = UNPARSED ] && { printf '%s (illisible)\n' "$file"; continue; }
    kind=$(jq -r '.k' <<<"$value" 2>/dev/null) || continue
    str=$(jq -r '.v' <<<"$value" 2>/dev/null) || continue
    case "$str" in
      *factory-review*)
        if [ "$file" = ./k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml ] &&
          { [ "$str" = factory-review ] || [ "$str" = factory-review-control ]; }; then continue; fi
        case "$file" in
          ./k8s/applications/platform/agentgateway/review-llm-key.yaml | \
            ./k8s/applications/platform/agentgateway/eso-k8s-reader-rbac.yaml | \
            ./k8s/applications/platform/agentgateway/resources.yaml)
            gateway_field_only "$root/$file" "$str" && continue ;;
        esac
        printf '%s: %s\n' "$file" "$str" ;;
      *[*?[]*)
        case "$kind" in ApplicationSet|Application) ;; *) continue ;; esac
        # shellcheck disable=SC2053  # motif voulu : la chaîne est un glob
        if [[ k8s/optional/factory-review == $str ]]; then printf '%s: glob %s\n' "$file" "$str"; fi ;;
    esac
  done
}
refs=$(dormant_scan "$repo_root")
[ -z "$refs" ] || fail "case=dormant refs=$(printf '%s' "$refs" | tr '\n' ' ')"
cases=$((cases + 1))
# Auto-tests : référence directe, dans docs/, par échappement YAML, par glob.
mkdir -p "$tmp/fake/k8s/applications/x" "$tmp/fake/docs/zz"
for body in 'resources: ["../../../optional/factory-review"]' 'resources: ["../../../optional/f\x61ctory-review"]' \
  '{kind: ApplicationSet, spec: {generators: [{git: {directories: [{path: "k8s/optional/factory-*"}]}}]}}'; do
  printf '%s\n' "$body" >"$tmp/fake/k8s/applications/x/kustomization.yaml"
  [ -n "$(dormant_scan "$tmp/fake")" ] || fail "case=dormant-self-test body=$body"
  cases=$((cases + 1))
done
rm "$tmp/fake/k8s/applications/x/kustomization.yaml"
# Auto-test du lot 4 : dans resources.yaml de la passerelle, la chaîne exacte hors des champs admis est
# refusée (un ApplicationSet glissé là), au champ admis elle passe.
mkdir -p "$tmp/fake/k8s/applications/platform/agentgateway"
gw="$tmp/fake/k8s/applications/platform/agentgateway/resources.yaml"
printf '%s\n' '{kind: CiliumNetworkPolicy, spec: {ingress: [{fromEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": factory-review}}]}]}}' >"$gw"
[ -z "$(dormant_scan "$tmp/fake")" ] || fail "case=dormant-self-test-gateway-allowed"
cases=$((cases + 1))
printf '%s\n' '---' '{kind: ApplicationSet, spec: {generators: [{list: {elements: [{name: factory-review}]}}]}}' >>"$gw"
[ -n "$(dormant_scan "$tmp/fake")" ] || fail "case=dormant-self-test-gateway-appset"
cases=$((cases + 1))
rm "$gw"
printf 'resources: ["../../k8s/optional/factory-review"]\n' >"$tmp/fake/docs/zz/kustomization.yaml"
[ -n "$(dormant_scan "$tmp/fake")" ] || fail "case=dormant-self-test-docs"
cases=$((cases + 1))
# Politique clusterwide : les deux namespaces exclus de clusterwide-dns-kubeapi (10.0.0.0/8, API, DNS « * »).
cw="$repo_root/k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml"
for ns in factory-review factory-review-control; do
  yq -e "select(.metadata.name == \"clusterwide-dns-kubeapi\") | .spec.endpointSelector.matchExpressions[]
    | select(.key == \"k8s:io.kubernetes.pod.namespace\" and .operator == \"NotIn\") | .values[] | select(. == \"$ns\")" \
    "$cw" >/dev/null 2>&1 || fail "case=clusterwide-exclusion ns=$ns"
  cases=$((cases + 1))
done
has '[.[].kind] | unique == ["CiliumNetworkPolicy", "ExternalSecret", "Namespace", "Role", "RoleBinding", "ServiceAccount"]' kinds
# Lot 4 : une seule source de Secret, la clé Agentgateway des revues, générée dans le cluster.
has '[.[] | select(.kind == "ExternalSecret")] | length == 1 and .[0].metadata.namespace == "factory-review"
  and .[0].spec.secretStoreRef == {"kind": "ClusterSecretStore", "name": "k8s-agentgateway"}
  and .[0].spec.target.name == "factory-review-llm"
  and .[0].spec.data == [{"secretKey": "FACTORY_REVIEW_AGENTGATEWAY_KEY",
       "remoteRef": {"key": "llm-factory-review", "property": "FACTORY_REVIEW_AGENTGATEWAY_KEY"}}]' review-llm-secret
# Pod Security « restricted » sur les deux namespaces.
has '[.[] | select(.kind == "Namespace") | .metadata.labels["pod-security.kubernetes.io/enforce"]] == ["restricted", "restricted"]' psa
has '[.[] | select(.kind == "Namespace") | .metadata.name] | sort == ["factory-review", "factory-review-control"]' namespaces
# Comptes de service : aucun jeton monté par défaut.
has '[.[] | select(.kind == "ServiceAccount") | .automountServiceAccountToken] | all(. == false)' sa-no-token
# Runner : droits bornés dans factory-review, aucun sur les Secrets, aucune suppression ni modification.
has '[.[] | select(.kind == "Role")] | length == 1 and .[0].metadata.namespace == "factory-review"' one-role
has '[.[] | select(.kind == "Role") | .rules[] | .resources[]] | index("secrets") == null' no-secrets
has '[.[] | select(.kind == "Role") | .rules[] | .verbs[]] | all(IN("create", "get", "list", "watch"))' verbs
has '[.[] | select(.kind == "Role") | .rules[] | select(.resources | index("pods/log")) | .verbs] == [["get"]]' pods-log
has '[.[] | select(.kind == "RoleBinding") | .subjects] == [[{"kind": "ServiceAccount", "name": "review-runner", "namespace": "factory-review-control"}]]' binding
# Réseau : refus par défaut dans les deux namespaces ; pods de revue vers DNS et Agentgateway seulement.
has '[.[] | select(.kind == "CiliumNetworkPolicy") | select(.spec.endpointSelector == {}) | .metadata.namespace] | sort == ["factory-review", "factory-review-control"]' default-deny
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == "factory-review") | .spec.egress[]
      | keys] | all(. == ["toEndpoints", "toPorts"])' review-egress-endpoints-only
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == "factory-review") | .spec.egress[]
      | .toEndpoints[].matchLabels["k8s:io.kubernetes.pod.namespace"]] | sort == ["agentgateway", "kube-system"]' review-egress-targets
has '[.[] | select(.kind == "CiliumNetworkPolicy") | .spec.ingress[] | .fromEndpoints[].matchLabels] | all(. == {"factory.review/no-ingress": "true"})' no-ingress
# DNS limité aux noms utiles : jamais « * ».
has '[.[] | select(.kind == "CiliumNetworkPolicy") | .spec.egress[] | .toPorts[]? | .rules.dns[]? | .matchPattern] | all(. == null)' dns-no-pattern
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == "factory-review") | .spec.egress[] | .toPorts[]? | .rules.dns[]? | .matchName] == ["agentgateway.agentgateway.svc.cluster.local"]' review-dns
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == "factory-review-control") | .spec.egress[] | .toPorts[]? | .rules.dns[]? | .matchName] | sort == ["api.github.com", "codeload.github.com", "github.com"]' runner-dns

echo "OPTIO_REVIEW_MANIFESTS=PASS cases=$cases"
