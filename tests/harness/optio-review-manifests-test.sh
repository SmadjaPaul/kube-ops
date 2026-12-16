#!/usr/bin/env bash
# PLT-676 : manifestes de l'option B (k8s/optional/factory-review), projet Argo et références, hors réseau.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$repo_root/k8s/optional/factory-review"
for tool in kustomize yq jq node; do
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

# Dormant : aucun fichier du dépôt, hors ce dossier, ne mène au dossier :
#   - fichiers YAML, JSON et tout fichier nommé « kustomization* » (sans tenir compte de la casse ni de
#     l'extension) : chaque chaîne est décodée (yq, jq), docs/ compris ;
#   - une chaîne qui contient « factory-review » est refusée, sauf les deux valeurs d'exclusion de la
#     politique clusterwide et les valeurs exactes de la clé de revue dans les champs Agentgateway admis (lot 4) ;
#   - dans une Application ou un ApplicationSet (seuls à accepter des globs), un motif est développé
#     (accolades comprises) et refusé s'il couvre k8s/optional/factory-review ;
#   - un fichier illisible est jugé sur son texte brut ;
#   - un lien symbolique qui mène dans le dossier est refusé, où qu'il soit.
# Le jugement des chaînes est fait par node, sans eval ni développement par le shell.
# shellcheck disable=SC2016  # script de sh -c : ses variables s'étendent dans sh, pas ici
dormant_scan() { # dormant_scan <racine> : écrit les références trouvées
  local root=$1
  (cd "$root" && find . -path ./.git -prune -o -path ./node_modules -prune -o -path ./k8s/optional/factory-review -prune \
    -o \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' -o -iname 'kustomization*' \) -type f -print0 |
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
  grep -E 'factory-review|UNPARSED|"k":"(ApplicationSet|Application)".*[*?[{]' |
  node -e '
    const cw = "./k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml";
    const target = "k8s/optional/factory-review";
    // Lot 4: exact values in exact fields only; all occurrences must be accounted for.
    const gw = "./k8s/applications/platform/agentgateway/";
    const allowed = new Map([
      [gw + "review-llm-key.yaml:llm-factory-review", `(select(.kind == "Password") | .metadata.name), (select(.kind == "ExternalSecret") | .metadata.name, .spec.target.name, .spec.dataFrom[].sourceRef.generatorRef.name)`],
      [gw + "review-llm-key.yaml:llm-factory-review-control", `(select(.kind == "Password") | .metadata.name), (select(.kind == "ExternalSecret") | .metadata.name, .spec.target.name, .spec.dataFrom[].sourceRef.generatorRef.name)`],
      [gw + "eso-k8s-reader-rbac.yaml:llm-factory-review", `select(.kind == "Role") | .rules[].resourceNames[]`],
      [gw + "eso-k8s-reader-rbac.yaml:llm-factory-review-control", `select(.kind == "Role") | .rules[].resourceNames[]`],
      [gw + "resources.yaml:llm-factory-review", `select(.kind == "Deployment") | .spec.template.spec.containers[].envFrom[].secretRef.name`],
      [gw + "resources.yaml:llm-factory-review-control", `select(.kind == "Deployment") | .spec.template.spec.containers[].envFrom[].secretRef.name`],
      [gw + "resources.yaml:factory-review", `select(.kind == "CiliumNetworkPolicy") | .spec.ingress[].fromEndpoints[].matchLabels["k8s:io.kubernetes.pod.namespace"]`],
      // PLT-768 : entrée Agentgateway des seuls pods de la porte factory-review.
      [gw + "resources.yaml:factory-review-control", `select(.kind == "CiliumNetworkPolicy") | .spec.ingress[].fromEndpoints[].matchLabels["k8s:io.kubernetes.pod.namespace"]`],
      [gw + "resources.yaml:factory-review-gate", `select(.kind == "CiliumNetworkPolicy") | .spec.ingress[].fromEndpoints[].matchLabels["app.kubernetes.io/name"]`],
    ]);
    const gatewayFieldOnly = (file, value) => {
      const field = allowed.get(file + ":" + value);
      if (!field) return false;
      const count = (expr) => {
        const r = require("child_process").spawnSync("yq", ["eval-all", "-N", expr, require("path").resolve(process.argv[1], file)], {encoding: "utf8", env: {...process.env, S: value}});
        if (r.status !== 0 || !/^\d+(?:\s+\d+)*\s*$/.test(r.stdout)) return -1;
        return r.stdout.trim().split(/\s+/).reduce((n, s) => n + Number(s), 0);
      };
      const all = count("[.. | select(tag == \"!!str\" and . == strenv(S))] | length");
      const ok = count("[(" + field + ") | select(. == strenv(S))] | length");
      return all > 0 && all === ok;
    };
    // Développement des accolades {a,b} (imbriquées), puis motif glob -> regex (* et ** traversent « / »).
    const expand = (p) => {
      const m = /\{([^{}]*)\}/.exec(p);
      return m ? m[1].split(",").flatMap((alt) => expand(p.slice(0, m.index) + alt + p.slice(m.index + m[0].length))) : [p];
    };
    const toRe = (g) => new RegExp("^(\\./)?" + g.replace(/[.+^$()|\\]/g, "\\$&").replace(/\*+/g, ".*").replace(/\?/g, ".") + "(/.*)?$");
    const out = [];
    for (const raw of require("fs").readFileSync(0, "utf8").split("\n").filter(Boolean)) {
      const tab = raw.indexOf("\t"), file = raw.slice(0, tab), rest = raw.slice(tab + 1);
      if (rest === "UNPARSED") { out.push(file + " (illisible)"); continue; }
      let k, v;
      try { ({ k, v } = JSON.parse(rest)); } catch { out.push(file + " (illisible)"); continue; }
      if (v.includes("factory-review")) {
        if (file === cw && (v === "factory-review" || v === "factory-review-control")) continue;
        if (gatewayFieldOnly(file, v)) continue;
        out.push(file + ": " + v); continue;
      }
      // Un chemin ne contient ni espace, ni guillemet, ni deux-points (sinon : JSON ou texte, pas un motif).
      if ((k === "ApplicationSet" || k === "Application") && /[*?[{]/.test(v) && !/[\s":]/.test(v)) {
        let hit = false;
        for (const g of expand(v)) { try { if (toRe(g).test(target)) hit = true; } catch { hit = true; } }
        if (hit) out.push(file + ": glob " + v);
      }
    }
    if (out.length) console.log(out.join("\n"));' "$root"
  # Liens symboliques vers le dossier (ou vers un parent qui le contient).
  (cd "$root" && find . -path ./.git -prune -o -type l -print) | while IFS= read -r link; do
    real=$(cd "$root" && node -e 'try { console.log(require("fs").realpathSync(process.argv[1])) } catch { console.log("") }' "$link")
    dir=$(cd "$root" && node -e 'console.log(require("path").resolve("k8s/optional/factory-review"))')
    case "$real/" in "$dir"/*|"${dir%/factory-review}/") printf '%s: lien vers %s\n' "$link" "$real" ;; esac
    case "$dir/" in "$real"/*) [ -n "$real" ] && printf '%s: lien vers un parent %s\n' "$link" "$real" ;; esac
  done
}
# Lot 5a (PLT-683) : le dossier est synchronisé. Les seules références admises hors du dossier sont celles
# ci-dessous, comparées ligne à ligne (en trop ou en moins : refus) : projet et ApplicationSet dédiés,
# et admission des Jobs.
admitted_refs() {
  local root='./k8s/bootstrap/argocd-root' sec='./k8s/infrastructure/security/optio-agents'
  local set="$root/factory-review-applicationset.yaml" proj="$root/factory-review-project.yaml"
  local vap="$sec/review-job-admission.yaml" v
  for v in factory-review-project.yaml factory-review-applicationset.yaml; do echo "$root/kustomization.yaml: $v"; done
  for v in factory-review factory-review k8s/optional/factory-review factory-review factory-review factory-review; do
    echo "$set: $v"
  done
  for v in factory-review factory-review factory-review factory-review-control factory-review factory-review-control; do
    echo "$proj: $v"
  done
  # PLT-683 : Job manuel du CronJob review-runner (identité agent-operator), voir cronjob-run.tsv.
  echo "$root/infrastructure-project.yaml: factory-review-control"
  echo "$root/apps-project.yaml: !factory-review-control"
  local ao='./k8s/infrastructure/security/agent-operator'
  for v in factory-review-control factory-review-control; do echo "$ao/cronjob-run-infra.yaml: $v"; done
  for v in factory-review-control factory-review-control; do echo "$ao/validatingadmissionpolicy.yaml: $v"; done
  echo "$ao/validatingadmissionpolicy.yaml: ['factory-review-control/review-runner', 'home-assistant/ha-agent-mcp-smoke', 'home-assistant/ha-agent-music-smoke', 'home-assistant/ha-mcp-token-rotate', 'music-assistant/ma-reconcile-apply', 'music-assistant/ma-reconcile-plan', 'music-assistant/ma-sync', 'velero/ha-restore-drill']"
  for v in factory-review-job-guard factory-review-job-guard factory-review-job-guard factory-review; do echo "$vap: $v"; done
  yq -r 'select(.kind == "ValidatingAdmissionPolicy") | .spec.validations[] | (.expression, .message)
    | select(. != null) | select(contains("factory-review")) | sub("\n"; " ")' "$repo_root/${vap#./}" |
    sed "s|^|$vap: |"
}
refs=$(dormant_scan "$repo_root")
diff <(printf '%s\n' "$refs" | LC_ALL=C sort) <(admitted_refs | LC_ALL=C sort) >"$tmp/refs.diff" ||
  fail "case=admitted-refs diff=$(tr '\n' ' ' <"$tmp/refs.diff")"
cases=$((cases + 1))
# Projet limité aux deux namespaces, types en liste fermée, jamais de Secret ni de joker.
proj="$repo_root/k8s/bootstrap/argocd-root/factory-review-project.yaml"
appset="$repo_root/k8s/bootstrap/argocd-root/factory-review-applicationset.yaml"
yq -o=json "$proj" >"$tmp/project.json"
yq -o=json "$appset" >"$tmp/appset.json"
jq -e '.spec.sourceRepos == ["https://github.com/SmadjaPaul/kube-ops.git"]
  and .spec.destinations == [{"namespace": "factory-review", "server": "https://kubernetes.default.svc"},
                             {"namespace": "factory-review-control", "server": "https://kubernetes.default.svc"}]
  and .spec.clusterResourceWhitelist == [{"group": "", "kind": "Namespace", "name": "factory-review"},
                                         {"group": "", "kind": "Namespace", "name": "factory-review-control"}]
  and ([.spec.namespaceResourceWhitelist[] | .group, .kind] | all(. != "*" and . != "Secret" and . != "Job" and . != "Pod"))
  and (.spec | has("sourceNamespaces") | not)' "$tmp/project.json" >/dev/null || fail "case=project-bounds"
jq -e --slurpfile all "$tmp/all.json" '([.spec.clusterResourceWhitelist[], .spec.namespaceResourceWhitelist[] | .kind]) as $ok
  | [$all[0][].kind] | all(IN($ok[]))' "$tmp/project.json" >/dev/null || fail "case=project-covers-kinds"
jq -e '.spec.template.spec.project == "factory-review"
  and [.spec.generators[].git.directories[].path] == ["k8s/optional/factory-review"]
  and .spec.syncPolicy.preserveResourcesOnDeletion == true' "$tmp/appset.json" >/dev/null || fail "case=appset-bounds"
cases=$((cases + 3))
# Lot 5a : le CronJob du runner reste suspendu. PLT-768 : porte active. PLT-694 : mergeur en dry-run.
has '[.[] | select(.kind == "CronJob") | [.metadata.name, .spec.suspend]] | sort == [["factory-merge", false], ["factory-review-gate", false], ["review-runner", true]]' cronjob-suspended
# ExternalSecret de revue : jamais de spec.dataFrom (une seule clé nommée, pas d'extraction en bloc).
# Sans ExternalSecret rendu (avant #2260), la garde est vide ; l'auto-test prouve qu'elle détecte.
no_data_from='[.[] | select(.kind == "ExternalSecret") | .spec | has("dataFrom")] | any | not'
has "$no_data_from" external-secret-no-data-from
if jq -e "$no_data_from" <<<'[{"kind": "ExternalSecret", "spec": {"dataFrom": [{"extract": {"key": "x"}}]}}]' >/dev/null; then
  fail "case=external-secret-no-data-from-self-test"
fi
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
printf 'resources: ["../../k8s/optional/factory-review"]\n' >"$tmp/fake/docs/zz/kustomization.yaml"
[ -n "$(dormant_scan "$tmp/fake")" ] || fail "case=dormant-self-test-docs"
cases=$((cases + 1))
rm "$tmp/fake/docs/zz/kustomization.yaml"
# Relecture de #2253 : fichier sans extension, glob à accolades, lien symbolique.
printf 'resources: ["../../../optional/factory-review"]\n' >"$tmp/fake/k8s/applications/x/Kustomization"
[ -n "$(dormant_scan "$tmp/fake")" ] || fail "case=dormant-self-test-no-extension"
rm "$tmp/fake/k8s/applications/x/Kustomization"
printf '{kind: ApplicationSet, spec: {generators: [{git: {directories: [{path: "k8s/optional/{factory,x}-review"}]}}]}}\n' \
  >"$tmp/fake/k8s/applications/x/appset.yaml"
[ -n "$(dormant_scan "$tmp/fake")" ] || fail "case=dormant-self-test-braces"
rm "$tmp/fake/k8s/applications/x/appset.yaml"
mkdir -p "$tmp/fake/k8s/optional/factory-review"
ln -s ../k8s/optional/factory-review "$tmp/fake/docs/link"
[ -n "$(dormant_scan "$tmp/fake")" ] || fail "case=dormant-self-test-symlink"
rm "$tmp/fake/docs/link"
[ -z "$(dormant_scan "$tmp/fake")" ] || fail "case=dormant-self-test-clean out=$(dormant_scan "$tmp/fake")"
cases=$((cases + 4))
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
# Politique clusterwide : les deux namespaces exclus de clusterwide-dns-kubeapi (10.0.0.0/8, API, DNS « * »).
cw="$repo_root/k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml"
for ns in factory-review factory-review-control; do
  yq -e "select(.metadata.name == \"clusterwide-dns-kubeapi\") | .spec.endpointSelector.matchExpressions[]
    | select(.key == \"k8s:io.kubernetes.pod.namespace\" and .operator == \"NotIn\") | .values[] | select(. == \"$ns\")" \
    "$cw" >/dev/null 2>&1 || fail "case=clusterwide-exclusion ns=$ns"
  cases=$((cases + 1))
done
has '[.[].kind] | unique == ["CiliumNetworkPolicy", "CronJob", "ExternalSecret", "Namespace", "Role", "RoleBinding", "ServiceAccount"]' kinds
# Lot 4 : une seule source de Secret, la clé Agentgateway des revues, générée dans le cluster.
has '[.[] | select(.kind == "ExternalSecret" and .spec.target.name == "factory-review-llm")] | length == 1 and .[0].metadata.namespace == "factory-review"
  and .[0].spec.secretStoreRef == {"kind": "ClusterSecretStore", "name": "k8s-agentgateway"}
  and .[0].spec.data == [{"secretKey": "FACTORY_REVIEW_AGENTGATEWAY_KEY",
       "remoteRef": {"key": "llm-factory-review", "property": "FACTORY_REVIEW_AGENTGATEWAY_KEY"}}]' review-llm-secret
# Identifiant de tirage de l'image privée : un ExternalSecret par namespace, même clé Doppler, type dockerconfigjson,
# lu par le kubelet seulement (jamais par un Role : aucun Role du dossier ne nomme secrets).
has '[.[] | select(.kind == "ExternalSecret" and .spec.target.name == "factory-review-ghcr-pull")] | length == 2
  and ([.[].metadata.namespace] | sort == ["factory-review", "factory-review-control"])
  and all(.spec.secretStoreRef == {"kind": "ClusterSecretStore", "name": "doppler-cluster"}
    and .spec.data == [{"secretKey": "token", "remoteRef": {"key": "APP_FACTORY_ARC_GHCR_READ_TOKEN"}}]
    and .spec.target.template.type == "kubernetes.io/dockerconfigjson")' ghcr-pull-secrets
has '[.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.imagePullSecrets] == [range(3) | [{"name": "factory-review-ghcr-pull"}]]' runner-pull-secret
# Pod Security « restricted » sur les deux namespaces.
has '[.[] | select(.kind == "Namespace") | .metadata.labels["pod-security.kubernetes.io/enforce"]] == ["restricted", "restricted"]' psa
has '[.[] | select(.kind == "Namespace") | .metadata.name] | sort == ["factory-review", "factory-review-control"]' namespaces
# Comptes de service : aucun jeton monté par défaut.
has '[.[] | select(.kind == "ServiceAccount") | .automountServiceAccountToken] | all(. == false)' sa-no-token
# Runner : droits bornés dans factory-review, aucun sur les Secrets, aucune suppression ni modification.
has '[.[] | select(.kind == "Role")] | length == 2 and ([.[].metadata.namespace] | sort == ["factory-review", "factory-review-control"])' two-roles
has '[.[] | select(.kind == "Role") | .rules[] | .resources[]] | index("secrets") == null' no-secrets
has '[.[] | select(.kind == "Role" and .metadata.namespace == "factory-review") | .rules[] | .verbs[]] | all(IN("create", "get", "list", "watch"))' verbs
# Registre : seul droit du runner dans factory-review-control, limité à une ConfigMap nommée (create sans nom, update nommé).
has '[.[] | select(.kind == "Role" and .metadata.namespace == "factory-review-control") | .rules] == [[{"apiGroups": [""], "resources": ["configmaps"], "verbs": ["create"]}, {"apiGroups": [""], "resources": ["configmaps"], "resourceNames": ["factory-review-registry"], "verbs": ["get", "update"]}]]' registry-role
has '[.[] | select(.kind == "Role") | .rules[] | select(.resources | index("pods/log")) | .verbs] == [["get"]]' pods-log
has '[.[] | select(.kind == "RoleBinding") | .subjects] == [[{"kind": "ServiceAccount", "name": "review-runner", "namespace": "factory-review-control"}], [{"kind": "ServiceAccount", "name": "review-runner", "namespace": "factory-review-control"}]]' binding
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
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.name == "factory-review-control-baseline") | .spec.egress[] | .toPorts[]? | .rules.dns[]? | .matchName] | sort == ["api.github.com", "codeload.github.com", "github.com"]' runner-dns
# PLT-768 : l'accès à Agentgateway depuis factory-review-control est limité aux pods de la porte.
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.name == "factory-review-gate-llm") | .spec.endpointSelector] == [{"matchLabels": {"app.kubernetes.io/name": "factory-review-gate"}}]' gate-selector
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.name == "factory-review-gate-llm") | .spec.egress[] | .toPorts[]? | .rules.dns[]? | .matchName] == ["agentgateway.agentgateway.svc.cluster.local"]' gate-dns
# PLT-768 : le pod de la porte porte les clés. Liste des politiques réseau, destinations, image et commit figés :
# tout changement passe par ce test.
has '[.[] | select(.kind | test("NetworkPolicy")) | "\(.kind)/\(.metadata.namespace)/\(.metadata.name)"] | sort == [
  "CiliumNetworkPolicy/factory-review-control/factory-review-control-baseline",
  "CiliumNetworkPolicy/factory-review-control/factory-review-gate-llm",
  "CiliumNetworkPolicy/factory-review/factory-review-baseline"]' netpol-list
has 'def dest: [.spec.egress[] | del(.toPorts) + {ports: [.toPorts[].ports[] | "\(.port)/\(.protocol)"]}];
  def dns: {toEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}], ports: ["53/UDP", "53/TCP"]};
  def github: [{matchName: "github.com"}, {matchName: "api.github.com"}, {matchName: "codeload.github.com"}];
  [.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == "factory-review-control")]
  | sort_by(.metadata.name) | map(dest) == [
    [dns, {toEntities: ["kube-apiserver"], ports: ["6443/TCP", "443/TCP"]}, {toFQDNs: github, ports: ["443/TCP"]}],
    [dns, {toEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "agentgateway", app: "agentgateway"}}], ports: ["4000/TCP"]}]]' control-destinations
gate='.[] | select(.kind == "CronJob" and .metadata.name == "factory-review-gate") | .spec.jobTemplate.spec.template.spec'
image='ghcr.io/smadjapaul/factory-optio-pi@sha256:4844736b3ad009bf3aff9f75fb964b8c05e4efe44658ad946f993d2979ff158a'
gate_commit='e6cd90667883a280cfb84ac6d9fc3008456b2f97'
has "[$gate | (.initContainers + .containers)[] | [.name, .image]] == [[\"fetch-scripts\", \"$image\"], [\"gate\", \"$image\"]]" gate-image
has "[$gate | .initContainers[].env[] | select(.name == \"GATE_COMMIT\") | .value] == [\"$gate_commit\"]" gate-commit
digest=${image##*:}
has "[$gate | .containers[].env[] | select(.name == \"FACTORY_REVIEW_REVISION\") | .value | test(\"^${digest:0:12}([.][0-9]+)?$\")] == [true]" gate-revision
# PLT-768 : le filtre de chemins est livré, le contexte reste désactivé (aucune variable) ; l'activation vient dans une PR B qui fixera GATE_COMMIT sur le merge du filtre.
has "[$gate | .containers[].env[] | select(.name == \"FACTORY_REVIEW_CONTEXT\") | .value] == []" gate-review-context
has "[$gate | .initContainers[].command[2] | scan(\"https://[^ ]+\")] == [\"https://github.com/SmadjaPaul/kube-ops.git\"]" gate-source
has "[$gate | .containers[].command] == [[\"node\", \"/work/kube-ops/scripts/optio/factory-review-gate.mjs\"]]" gate-command
has "[$gate | .containers[].env[] | select(.name == \"AGENTGATEWAY_URL\") | .value] == [\"http://agentgateway.agentgateway.svc.cluster.local:4000\"]" gate-url
# PLT-903 : la porte demande l'alias de revue (MiniMax-M4), cible décidée par Paul le 16/12 ; retour arrière : retirer la ligne.
has "[$gate | .containers[].env[] | select(.name == \"FACTORY_REVIEW_MODEL\") | .value] == [\"review/default\"]" gate-review-model
has '[.[] | select(.kind == "ExternalSecret" and .spec.target.name == "factory-review-gate-llm") | [.metadata.namespace, .spec.data[].remoteRef.key]]
  == [["factory-review-control", "llm-factory-review-control"]]' gate-llm-source

# PLT-694 : mergeur actif sur la documentation seule, code épinglé ; sa clé n'est montée que dans son pod.
merge='.[] | select(.kind == "CronJob" and .metadata.name == "factory-merge") | .spec.jobTemplate.spec.template.spec'
has "[$merge | .containers[].env[] | select(.name == \"FACTORY_MERGE\") | .value] == [\"enabled\"]" merge-enabled
has "[$merge | .initContainers[].env[] | select(.name == \"MERGE_COMMIT\") | .value] == [\"7b2ecfb77c8602133b54e07a4a4ae75ba79029e2\"]" merge-commit
has "[$merge | .containers[].command] == [[\"node\", \"/work/kube-ops/scripts/optio/factory-merge.mjs\"]]" merge-command
# Le pod clone le dépôt sous /tmp : trop petit, une grosse PR le fait évincer à chaque passage.
has "[$merge | .volumes[] | select(.name == \"tmp\") | .emptyDir.sizeLimit] == [\"1Gi\"]" merge-tmp
has "[$merge | (.initContainers + .containers)[] | .image] == [\"$image\", \"$image\"]" merge-image
has "[$merge | .automountServiceAccountToken, [.containers[].env[] | select(has(\"valueFrom\"))]] == [false, []]" merge-no-token
has '[.[] | select(.kind == "CronJob") | select([.spec.jobTemplate.spec.template.spec.volumes[]?.secret.secretName] | index("factory-merge-app")) | .metadata.name] == ["factory-merge"]' merge-key-only
# L'environnement doit couvrir les deux jobs qui lisent la clé du revert bot.
grep -qF 'les deux jobs `revert` et `merge-revert`' "$repo_root/docs/operations/factory-merge.md" || fail "case=revert-environment-jobs"
cases=$((cases + 1))

# PLT-683 : le projet Argo `infrastructure` autorise `factory-review-control` mais pas ses types. Seuls le Role et le
# RoleBinding `agent-operator-cronjob-run` (Job manuel du relecteur) peuvent y être déployés depuis k8s/infrastructure.
infra_files=$( (cd "$repo_root" && grep -rl 'factory-review-control' k8s/infrastructure || true) | LC_ALL=C sort | tr '\n' ' ')
[ "$infra_files" = "k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml k8s/infrastructure/security/agent-operator/cronjob-run-infra.yaml k8s/infrastructure/security/agent-operator/cronjob-run.tsv k8s/infrastructure/security/agent-operator/validatingadmissionpolicy.yaml " ] ||
  fail "case=infra-factory-review-control files=$infra_files"
# Dans cronjob-run-infra.yaml, seuls des Role et RoleBinding (le VAP est un objet de cluster nommé par admitted-refs).
infra_kinds=$(grep -h '^kind:' "$repo_root/k8s/infrastructure/security/agent-operator/cronjob-run-infra.yaml" | LC_ALL=C sort -u | tr '\n' ' ')
[ "$infra_kinds" = "kind: Role kind: RoleBinding " ] || fail "case=infra-run-infra-kinds kinds=$infra_kinds"
cases=$((cases + 1))

echo "OPTIO_REVIEW_MANIFESTS=PASS cases=$cases"
