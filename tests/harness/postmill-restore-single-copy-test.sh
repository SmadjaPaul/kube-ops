#!/usr/bin/env bash
# PLT-1088 : une seule copie par essai, et sa mémoire. Contrôle statique du rendu (Argo CD n'applique jamais
# le Cluster ; un Job sans hook ni TTL le crée), puis le script du Job joué avec un faux kubectl. Chaque règle
# a un témoin négatif. Aucun accès cluster.
set -euo pipefail
for cmd in kustomize yq jq; do command -v "$cmd" >/dev/null || { echo "ERROR: $cmd required" >&2; exit 2; }; done

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
drill="$repo_root/k8s/applications/platform/postmill-restore-drill"
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
fail() { echo "POSTMILL_RESTORE_SINGLE_COPY=FAIL $*" >&2; exit 1; }

kustomize build "$drill" | yq eval-all -o=json -I=0 '.' | jq -s 'map(select(type == "object"))' >"$work/render.json"

# Une ligne par règle enfreinte dans le rendu lu sur stdin.
violations() {
  jq -r '
    def one(k): [.[] | select(.kind == k)];
    (one("Cluster")) as $c | (one("Job")) as $j | (one("ConfigMap")) as $m |
    (if ($c | length) != 1 then "cluster_count" else
      $c[0].metadata.annotations as $a |
      (if $a["argocd.argoproj.io/hook"] != "Skip" then "cluster_applied_by_argo" else empty end),
      (if $a["argocd.argoproj.io/sync-options"] != "Prune=false,Delete=false" then "cluster_prunable" else empty end),
      (if $c[0].spec.resources.limits.memory != "2Gi" then "memory_limit" else empty end),
      (if $c[0].spec.resources.requests.memory != "768Mi" then "memory_request" else empty end)
    end),
    (.[] | select(.kind != "Cluster") | select(.metadata.annotations["argocd.argoproj.io/hook"] != null) | "hook"),
    (if ($j | length) != 1 then "job_count" else $j[0] |
      (if .metadata.name != "postmill-restore-create-3" then "job_name" else empty end),
      (if .spec.ttlSecondsAfterFinished != null then "job_ttl" else empty end),
      (if ((.metadata.annotations["argocd.argoproj.io/sync-options"] // "") | test("Force|Replace")) then "job_replaced" else empty end),
      (if (.spec.activeDeadlineSeconds // 99999) > 600 then "job_unbounded" else empty end),
      (if (.spec.template.spec.containers[0].args[0] | test("kubectl[^\n]* (apply|replace|delete|patch) ")) then "job_writes_more_than_create" else empty end)
    end),
    (if [.[] | select(.kind == "Role") | .rules[] | {r: .resources, v: .verbs}] != [{r: ["clusters"], v: ["create"]}] then "create_rights" else empty end),
    (if ($m | length) != 1 or $m[0].metadata.name != "postmill-restore-cluster" then "manifest_missing" else empty end)
  '
}
found="$(violations <"$work/render.json")"
[ -z "$found" ] || fail "reason=render $(tr '\n' ' ' <<<"$found")"

# Ce que le Job crée est exactement le Cluster que les contrôles statiques lisent au rendu.
same_manifest() { # $1 rendu
  jq -r '.[] | select(.kind == "ConfigMap") | .data["cluster.yaml"]' "$1" | yq -o=json '.' | jq -S . >"$work/created.json"
  jq -S '.[] | select(.kind == "Cluster")' "$1" >"$work/rendered.json"
  cmp -s "$work/created.json" "$work/rendered.json"
}
same_manifest "$work/render.json" || fail "reason=created_manifest_differs"
jq '(.[] | select(.kind == "Cluster")).spec.instances = 2' "$work/render.json" >"$work/drift.json"
if same_manifest "$work/drift.json"; then fail "reason=manifest_witness_not_detected"; fi

# Témoins négatifs : chaque mutation donne sa raison.
while IFS='|' read -r want mutation; do
  got="$(jq "$mutation" "$work/render.json" | violations)"
  grep -qx "$want" <<<"$got" || fail "reason=witness_${want}_not_detected"
done <<'WITNESSES'
cluster_applied_by_argo|(.[] | select(.kind == "Cluster")).metadata.annotations = {"argocd.argoproj.io/hook": "Sync", "argocd.argoproj.io/hook-delete-policy": "BeforeHookCreation"}
cluster_applied_by_argo|del((.[] | select(.kind == "Cluster")).metadata.annotations)
cluster_prunable|del((.[] | select(.kind == "Cluster")).metadata.annotations["argocd.argoproj.io/sync-options"])
cluster_prunable|(.[] | select(.kind == "Cluster")).metadata.annotations["argocd.argoproj.io/sync-options"] = "Prune=false"
memory_limit|(.[] | select(.kind == "Cluster")).spec.resources.limits.memory = "1Gi"
memory_request|(.[] | select(.kind == "Cluster")).spec.resources.requests.memory = "256Mi"
hook|(.[] | select(.kind == "Job")).metadata.annotations["argocd.argoproj.io/hook"] = "Sync"
job_ttl|(.[] | select(.kind == "Job")).spec.ttlSecondsAfterFinished = 60
job_replaced|(.[] | select(.kind == "Job")).metadata.annotations["argocd.argoproj.io/sync-options"] = "Force=true,Replace=true"
job_unbounded|del((.[] | select(.kind == "Job")).spec.activeDeadlineSeconds)
job_writes_more_than_create|(.[] | select(.kind == "Job")).spec.template.spec.containers[0].args[0] |= gsub(" create "; " apply ")
create_rights|(.[] | select(.kind == "Role")).rules[0].verbs += ["delete"]
WITNESSES

# --- comportement : le script du Job avec un faux kubectl. Le cluster est un fichier ; `create` est atomique
# et ne remplace jamais, comme l'API. LATE : l'objet est créé mais la réponse n'arrive pas (26/12/2026).
jq -r '.[] | select(.kind == "Job") | .spec.template.spec.containers[0].args[0]' "$work/render.json" >"$work/create.sh"
mkdir "$work/bin"
cat >"$work/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
if [ "$*" != "-n postmill-restore-drill create -f /manifest/cluster.yaml" ]; then echo "$*" >>"$STATE/unexpected"; exit 1; fi
[ -z "${DENIED:-}" ] || { echo 'Error from server (Forbidden): fictif' >&2; exit 1; }
if [ -e "$STATE/cluster" ]; then echo 'Error from server (AlreadyExists): fictif' >&2; exit 1; fi
echo created >>"$STATE/created"
echo "copy-$(wc -l <"$STATE/created" | tr -d ' ')" >"$STATE/cluster"
[ -z "${LATE:-}" ] || { echo 'Error from server (Timeout): request did not complete within requested timeout' >&2; exit 1; }
FAKE
chmod +x "$work/bin/kubectl"
attempt() { # $1 cas, $2 code attendu, $3 verdict attendu ; le reste : réglages
  local name=$1 want_rc=$2 want=$3 rc=0 out
  shift 3
  out=$(env "$@" STATE="$work/$name" TERMINATION_LOG="$work/$name/end" PATH="$work/bin:$PATH" bash -c "$(cat "$work/create.sh")" 2>&1) || rc=$?
  { [ "$rc" = "$want_rc" ] && [ "$out" = "$want" ] && [ "$(cat "$work/$name/end")" = "$want" ]; } ||
    fail "reason=${name}_output rc=$rc $out"
  [ ! -e "$work/$name/unexpected" ] || fail "reason=${name}_unexpected_call"
}
mkdir "$work/late" "$work/denied"
attempt late 1 'COPY_CREATE=NOT_PASS reason=create_failed' LATE=1
# Essais suivants (pod relancé) : la copie tardive reste la même.
attempt late 0 'COPY_CREATE=PASS copy=already_there'
attempt late 0 'COPY_CREATE=PASS copy=already_there'
{ [ "$(cat "$work/late/cluster")" = copy-1 ] && [ "$(wc -l <"$work/late/created" | tr -d ' ')" = 1 ]; } ||
  fail "reason=second_copy"
attempt denied 1 'COPY_CREATE=NOT_PASS reason=create_failed' DENIED=1
[ ! -e "$work/denied/cluster" ] || fail "reason=denied_created"

echo "POSTMILL_RESTORE_SINGLE_COPY=PASS"
