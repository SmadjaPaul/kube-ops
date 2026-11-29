#!/usr/bin/env bash
# PLT-601 : un workload a volume ramene a zero par KEDA doit rester leve pendant les sauvegardes.
#
# Velero (copie de fichiers) ne copie un volume qu'avec un pod ; Longhorn ne sauvegarde pas un volume
# detache (allowRecurringJobWhileVolumeDetached: false, PLT-187). Sans reveil, la perte est
# silencieuse (sauvegarde « Completed »).
#
# Pour chaque ScaledObject a minReplicaCount 0 dont la cible monte un PVC, le test exige un trigger
# `cron` UTC qui couvre la fenetre calculee depuis les planifications du depot :
#   - debut : au plus tard 5 min avant la premiere sauvegarde ;
#   - fin : au moins 30 min apres chaque Schedule Velero du namespace et 75 min apres chaque
#     RecurringJob Longhorn de sauvegarde (file sequentielle, concurrency 1).
# Une planification que le test ne sait pas lire est un echec. Le test refuse aussi des variantes
# cassees.
#
# Statique : rendu Kustomize local, aucun acces cluster, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

fail() {
  echo "KEDA_BACKUP_WINDOW=FAIL $*" >&2
  exit 1
}
blocked() {
  echo "KEDA_BACKUP_WINDOW=BLOCKED $*" >&2
  exit 2
}

command -v yq >/dev/null || blocked "missing_tool=yq"
command -v jq >/dev/null || blocked "missing_tool=jq"
command -v kustomize >/dev/null || blocked "missing_tool=kustomize"

grep -qx 'tests/harness/keda-backup-window-contract-test.sh' scripts/check-bash-tests.list ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

work="$(mktemp -d "${TMPDIR:-/tmp}/keda-backup-window.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# --- planifications du depot --------------------------------------------------------------
yq -o=json -I=0 'select(.kind == "Schedule")' k8s/infrastructure/controllers/velero/schedules/*.yaml |
  jq -s 'map(select(type == "object"))' >"$work/velero.json"
yq -o=json -I=0 'select(.kind == "RecurringJob")' k8s/infrastructure/storage/longhorn/*.yaml |
  jq -s 'map(select(type == "object" and (.spec.task | startswith("backup"))))' >"$work/longhorn.json"
[[ "$(jq length "$work/velero.json")" -gt 0 ]] || fail "reason=no_velero_schedule"
[[ "$(jq length "$work/longhorn.json")" -gt 0 ]] || fail "reason=no_longhorn_backup_job"

# --- contrat ------------------------------------------------------------------------------
# stdin : tableau JSON du rendu d'une racine. stdout : une ligne OK ou VIOLATION par workload a volume.
cat >"$work/contract.jq" <<'JQ'
def minutes: split(" ") as $f
  | if ($f | length) == 5 and ($f[0] | test("^[0-9]+$")) and ($f[1] | test("^[0-9]+$"))
    then ($f[1] | tonumber) * 60 + ($f[0] | tonumber) else null end;
def daily: type == "string" and (split(" ") | .[2:] == ["*", "*", "*"]) and (minutes != null);
. as $docs
| $docs[]
| select(.kind == "ScaledObject")
| select((.spec.minReplicaCount // 0) == 0 or .spec.idleReplicaCount == 0)
| . as $so
| $so.metadata.namespace as $ns
| ($so.spec.scaleTargetRef.kind // "Deployment") as $kind
| "\($ns)/\($so.metadata.name)" as $id
| [$docs[] | select(.kind == $kind and .metadata.namespace == $ns
     and .metadata.name == $so.spec.scaleTargetRef.name)] as $targets
| if ($targets | length) != 1 then "VIOLATION \($id) reason=target_not_rendered"
  elif ([$targets[0].spec.template.spec.volumes[]? | select(.persistentVolumeClaim)]
        + ($targets[0].spec.volumeClaimTemplates // []) | length) == 0 then empty
  else
    [$velero[0][] | (.spec.template.includedNamespaces // ["*"]) as $in
      | select(($in | index($ns)) or ($in | index("*")))
      | .spec.schedule | minutes] as $v
    | [$longhorn[0][] | .spec.cron | minutes] as $l
    | if any(($v + $l)[]; . == null) then "VIOLATION \($id) reason=unsupported_backup_cron"
      else
        (($v + $l | min) - 5) as $start_max
        | ([($v[] + 30), ($l[] + 75)] | max) as $end_min
        | if any($so.spec.triggers[]?;
               .type == "cron"
               and (.metadata.timezone == "Etc/UTC" or .metadata.timezone == "UTC")
               and (.metadata.start | daily) and (.metadata.end | daily)
               and ((.metadata.desiredReplicas // "0") | tonumber) >= 1
               and (.metadata.start | minutes) <= $start_max
               and (.metadata.end | minutes) >= $end_min)
          then "OK \($id)"
          else "VIOLATION \($id) reason=backup_window_not_covered start_max_utc_min=\($start_max) end_min_utc_min=\($end_min)"
          end
      end
  end
JQ

evaluate() { # <rendu json>
  jq -r --slurpfile velero "$work/velero.json" --slurpfile longhorn "$work/longhorn.json" \
    -f "$work/contract.jq" "$1"
}

# Fichiers suivis ou non ignores seulement : les charts telecharges par le rendu (charts/) sont ignores.
roots="$(git ls-files -co --exclude-standard -z -- 'k8s/*.yaml' | xargs -0 grep -lE '^kind: ScaledObject' |
  xargs -n1 dirname | sort -u)"
[[ -n $roots ]] || fail "reason=no_scaledobject_found"

: >"$work/results"
i=0
for root in $roots; do
  i=$((i + 1))
  rendered="$(bash scripts/lib/render-cache.sh render "$root")" || fail "reason=render_failed root=$root"
  yq -o=json -I=0 '.' "$rendered" | jq -s 'map(select(type == "object"))' >"$work/root-$i.json"
  evaluate "$work/root-$i.json" >>"$work/results"
done

if grep '^VIOLATION' "$work/results" >&2; then
  fail "reason=backup_window"
fi
checked="$(grep -c '^OK ' "$work/results" || true)"
[[ $checked -gt 0 ]] || fail "reason=no_volume_workload_checked"

# --- variantes cassees : chacune doit etre refusee ----------------------------------------
sample=""
for f in "$work"/root-*.json; do
  if evaluate "$f" | grep -q '^OK '; then
    sample="$f"
    break
  fi
done
cron='(.[] | select(.kind == "ScaledObject") | .spec.triggers[] | select(.type == "cron") | .metadata)'
for mutation in \
  'del(.[] | select(.kind == "ScaledObject") | .spec.triggers[] | select(.type == "cron"))' \
  "$cron.start = \"30 2 * * *\"" \
  "$cron.end = \"0 3 * * *\"" \
  "$cron.timezone = \"Europe/Paris\"" \
  "$cron.end = \"45 5 * * 1\"" \
  "$cron.desiredReplicas = \"0\""; do
  jq "$mutation" "$sample" >"$work/mutant.json"
  evaluate "$work/mutant.json" | grep -q '^VIOLATION' || fail "reason=mutant_accepted mutation=$mutation"
done

echo "KEDA_BACKUP_WINDOW=PASS workloads=$checked"
