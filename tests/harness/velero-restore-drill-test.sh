#!/usr/bin/env bash
# Filtres jq entre apostrophes : $r, $s sont des variables jq, pas du shell.
# shellcheck disable=SC2016
# Drill Velero isolé (scripts/velero-restore-drill.sh). Hors ligne : faux kubectl-ro.sh
# (KUBECTL_RO_SCRIPT) et fixtures JSON. Couvre : refus d'écraser la source, forme du
# Restore (namespaceMapping, modifier d'isolation, réseau coupé), preflight et verify en
# lecture seule, et la liste des sources du modifier restore-pvc-isolation.
# Usage : bash tests/harness/velero-restore-drill-test.sh
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"
SCRIPT="scripts/velero-restore-drill.sh"
MODIFIER_FILE="k8s/infrastructure/controllers/velero/restore-pvc-isolation.yaml"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/velero-restore-drill-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "ok   $*"; }
ko() {
  echo "FAIL $*" >&2
  fails=$((fails + 1))
}

BACKUP=velero-daily-vikunja-20261201023000
RESTORE=drill-vikunja-20261201120000

# ---- render : refus (code 2, rien sur stdout)
refuse() { # $1 = nom, suite = args
  local name="$1" out rc=0
  shift
  out=$(bash "$SCRIPT" render "$@" 2>"$tmp/$name.err") || rc=$?
  if [ "$rc" = 2 ] && [ -z "$out" ]; then ok "refus $name"; else ko "refus $name : rc=$rc sortie=${out:0:80}"; fi
}
refuse cible-egale-source --source vikunja --target vikunja --backup "$BACKUP"
refuse cible-velero --source vikunja --target velero --backup "$BACKUP"
refuse cible-production --source vikunja --target auth --backup "$BACKUP"
refuse cible-autre-app --source vikunja --target mealie --backup "$BACKUP"
refuse source-systeme --source kube-system --backup "$BACKUP"
refuse source-velero --source velero --backup "$BACKUP"
refuse source-jetable --source restore-vikunja --target restore-x --backup "$BACKUP"
refuse backup-hors-forme --source vikunja --backup "vikunja-manual"
refuse sans-backup --source vikunja
if grep -q "REFUS : la cible" "$tmp/cible-egale-source.err"; then ok "message de refus explicite"; else ko "message de refus absent"; fi

# ---- render : forme du drill
bash "$SCRIPT" render --source vikunja --backup "$BACKUP" --stamp 20261201120000 >"$tmp/render.json"
check() { # $1 = message, $2 = filtre jq booléen
  if jq -e "$2" "$tmp/render.json" >/dev/null; then ok "$1"; else ko "$1"; fi
}
check "un Namespace, une politique réseau, un Restore" \
  '[.items[].kind] == ["Namespace","CiliumNetworkPolicy","Restore"]'
check "cible par défaut restore-vikunja, étiquetée drill" \
  '.items[0].metadata.name == "restore-vikunja" and .items[0].metadata.labels["backup.smadja.dev/restore-drill"] == "true"'
check "Restore limité à la source et remappé" \
  '.items[2].spec.includedNamespaces == ["vikunja"] and .items[2].spec.namespaceMapping == {"vikunja":"restore-vikunja"}'
check "Restore nommé drill-<source>-<horodatage> dans velero" \
  ".items[2].metadata.name == \"$RESTORE\" and .items[2].metadata.namespace == \"velero\""
check "modifier d'isolation PVC référencé" \
  '.items[2].spec.resourceModifier == {"kind":"ConfigMap","name":"restore-pvc-isolation"}'
check "aucun contrôleur ni exposition restauré" \
  '.items[2].spec.includedResources | all(. as $r | ["deployments","statefulsets","services","httproutes.gateway.networking.k8s.io","ingresses"] | index($r) == null)'
check "objets CNPG exclus" \
  '.items[2].spec.labelSelector.matchExpressions == [{"key":"cnpg.io/cluster","operator":"DoesNotExist"}]'
check "objets existants jamais écrasés" '.items[2].spec.existingResourcePolicy == "none"'
check "réseau coupé dans la cible" \
  '.items[1].metadata.namespace == "restore-vikunja" and .items[1].spec.endpointSelector == {} and .items[1].spec.ingress == [{}] and .items[1].spec.egress == [{}]'

# ---- modifier : chaque source annoncée a la règle volumeName et la règle tracking-id
for src in karakeep mealie trilium vikunja sure matrix fleet; do
  if yq -o=json '.data["resource-modifier.yaml"]' "$MODIFIER_FILE" | jq -r '.' | yq -o=json '.' |
    jq -e --arg s "$src" '
      ([.resourceModifierRules[] | select(.conditions.groupResource == "persistentvolumeclaims"
          and ((.conditions.namespaces // []) | index($s) != null)
          and ((.mergePatches // []) | any(.patchData | test("volumeName"))))] | length) >= 1
      and ([.resourceModifierRules[] | select(.conditions.groupResource == "*.*"
          and ((.conditions.namespaces // []) | index($s) != null))] | length) >= 1' >/dev/null; then
    ok "modifier couvre $src"
  else
    ko "modifier ne couvre pas $src"
  fi
done

# ---- faux kubectl-ro.sh : journalise, sert les fixtures, honore -l
cat >"$tmp/kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
echo "RO $*" >>"${FAKE_LOG:?}"
resource=""; name=""; selector=""; skip=""; seen_get=0
for a in "$@"; do
  if [ -n "$skip" ]; then
    [ "$skip" = "-l" ] && selector="$a"
    skip=""
    continue
  fi
  case "$a" in
    -l | --selector) skip="-l" ;;
    -n | -o | --cluster) skip="$a" ;;
    get) seen_get=1 ;;
    -*) ;;
    *) if [ "$seen_get" = 1 ] && [ -z "$resource" ]; then resource="$a"; elif [ -n "$resource" ] && [ -z "$name" ]; then name="$a"; fi ;;
  esac
done
file="$FIXTURE_DIR/$resource${name:+-$name}.json"
[ -f "$file" ] || { echo "fake: fixture absente ($file)" >&2; exit 3; }
if [ -n "$selector" ]; then
  jq --arg k "${selector%%=*}" --arg v "${selector#*=}" \
    '{items: [.items[]? | select((.metadata.labels[$k] // "") == $v)]}' "$file"
else
  cat "$file"
fi
SH
chmod +x "$tmp/kubectl-ro.sh"
fix="$tmp/fixtures"
mkdir -p "$fix"
export FIXTURE_DIR="$fix" FAKE_LOG="$tmp/ro.log" KUBECTL_RO_SCRIPT="$tmp/kubectl-ro.sh"

backup_fixture() { # $1 = phase
  jq -n --arg b "$BACKUP" --arg p "$1" \
    '{metadata:{name:$b,namespace:"velero"},spec:{includedNamespaces:["vikunja"]},status:{phase:$p}}' \
    >"$fix/backups.velero.io-$BACKUP.json"
}
ns_fixture() { # noms des namespaces existants
  jq -n --args '{items: [$ARGS.positional[] | {metadata:{name:.}}]}' "$@" >"$fix/namespaces.json"
}
modifier_fixture() { # $1 = fichier source du modifier
  yq -o=json '.' "$1" >"$fix/configmap-restore-pvc-isolation.json"
}

run() { # $1 = nom, $2 = rc attendu, $3 = marqueur ; suite = args
  local name="$1" want_rc="$2" want="$3" rc=0
  shift 3
  bash "$SCRIPT" "$@" >"$tmp/$name.out" 2>"$tmp/$name.err" || rc=$?
  if [ "$rc" = "$want_rc" ]; then ok "$name : rc=$rc"; else ko "$name : rc=$rc attendu=$want_rc ($(tr '\n' ' ' <"$tmp/$name.err" | head -c 200))"; fi
  [ -n "$want" ] || return 0
  if grep -qF -- "$want" "$tmp/$name.out"; then ok "$name : $want"; else ko "$name : '$want' absent : $(tr '\n' ' ' <"$tmp/$name.out")"; fi
}

# preflight
backup_fixture Completed
ns_fixture vikunja auth velero
modifier_fixture "$MODIFIER_FILE"
run preflight-ok 0 "PREFLIGHT=PASS" preflight --source vikunja --backup "$BACKUP"
ns_fixture vikunja restore-vikunja
run preflight-cible-existe 1 "namespace cible restore-vikunja existe déjà" preflight --source vikunja --backup "$BACKUP"
ns_fixture vikunja
backup_fixture PartiallyFailed
run preflight-backup-partiel 1 "PREFLIGHT=FAIL" preflight --source vikunja --backup "$BACKUP"
backup_fixture Completed
yq '.data["resource-modifier.yaml"] |= sub("- vikunja\n"; "")' "$MODIFIER_FILE" >"$tmp/modifier-sans-vikunja.yaml"
modifier_fixture "$tmp/modifier-sans-vikunja.yaml"
run preflight-modifier 1 "ne retire pas volumeName pour vikunja" preflight --source vikunja --backup "$BACKUP"
rm -f "$fix/namespaces.json"
run preflight-illisible 2 "PREFLIGHT=BLOCKED" preflight --source vikunja --backup "$BACKUP"

# verify
restore_fixture() { # $1 = phase, $2 = erreurs
  jq -n --arg r "$RESTORE" --arg b "$BACKUP" --arg p "$1" --argjson e "$2" \
    '{metadata:{name:$r,namespace:"velero"},spec:{backupName:$b},status:{phase:$p,errors:$e}}' \
    >"$fix/restores.velero.io-$RESTORE.json"
}
volumes_fixture() { # $1 = octets restaurés, $2 = phase du PodVolumeRestore
  jq -n --arg r "$RESTORE" --argjson n "$1" --arg p "$2" \
    '{items:[{metadata:{labels:{"velero.io/restore-name":$r}},
              spec:{pod:{name:"vikunja-0",namespace:"restore-vikunja"},volume:"files"},
              status:{phase:$p,progress:{totalBytes:$n}}}]}' >"$fix/podvolumerestores.velero.io.json"
  jq -n --arg b "$BACKUP" \
    '{items:[{metadata:{labels:{"velero.io/backup-name":$b}},
              spec:{pod:{name:"vikunja-0",namespace:"vikunja"},volume:"files"},
              status:{phase:"Completed",progress:{totalBytes:4096}}}]}' >"$fix/podvolumebackups.velero.io.json"
}
restore_fixture Completed 0
volumes_fixture 4096 Completed
run verify-ok 0 "VERIFY=PASS" verify --restore "$RESTORE"
volumes_fixture 1024 Completed
run verify-octets 1 "VERIFY=FAIL" verify --restore "$RESTORE"
volumes_fixture 4096 Failed
run verify-pvr-echec 1 "VERIFY=FAIL" verify --restore "$RESTORE"
volumes_fixture 4096 Completed
restore_fixture PartiallyFailed 2
run verify-restore-partiel 1 "VELERO_DRILL_RESTORE_PHASE=PartiallyFailed" verify --restore "$RESTORE"
run verify-nom-hors-forme 2 "" verify --restore "vikunja-restore"

# ---- drills CNPG : contrat lecture seule (PLT-202)
for drill in authentik-restore-drill cnpg-restore-drill; do
  if bash scripts/restore-drill-readonly-contract.sh "k8s/optional/$drill" >"$tmp/contract.out" 2>&1; then
    ok "$drill respecte le contrat lecture seule"
  else
    ko "$drill : $(tr '\n' ' ' <"$tmp/contract.out")"
  fi
done

# ---- drill BookOrbit et Matrix : un Job de vérification par base, exécuté avec de faux clients
drill_dir=k8s/optional/cnpg-restore-drill
kustomize build "$drill_dir" | yq ea -o=json -I=0 '.' | jq -s . >"$tmp/drill.json"
if jq -e '. as $d | [$d[] | select(.kind == "Cluster")] | length == 3 and all(.[]; . as $c
    | ($c.metadata.name + "-verify") as $job | [$d[] | select(.kind == "Job" and .metadata.name == $job)
    | .spec.template.spec.containers[0] | select(.image == $c.spec.imageName
        and any(.env[]; .name == "PGHOST" and .value == $c.metadata.name + "-rw"))] | length == 1)' \
  "$tmp/drill.json" >/dev/null; then
  ok "chaque base restaurée a son Job de vérification"
else
  ko "un Cluster du drill n'a pas de Job de vérification sur sa base"
fi
mkdir -p "$tmp/pg"
cat >"$tmp/pg/psql" <<'FAKE'
#!/usr/bin/env bash
case "$*" in *information_schema*) echo "${F_TABLES:-3}" ;; *pg_index*) echo "${F_INVALID:-0}" ;; *) echo 1 ;; esac
FAKE
printf '#!/usr/bin/env bash\nexit "${F_DUMP:-0}"\n' >"$tmp/pg/pg_dump"
chmod +x "$tmp/pg/psql" "$tmp/pg/pg_dump"
for base in bookorbit synapse mas; do
  jq -r --arg job "$base-restore-verify" '.[] | select(.kind == "Job" and .metadata.name == $job)
    | .spec.template.spec.containers[0].args[0]' "$tmp/drill.json" >"$tmp/verify.sh"
  for scenario in "F_NONE=0 0 PASS" "F_TABLES=0 1 reason=empty_schema" "F_INVALID=2 1 reason=invalid_index" "F_DUMP=1 1 reason=pg_dump"; do
    read -r fake want text <<<"$scenario"
    got=0
    out="$(env "$fake" PATH="$tmp/pg:$PATH" bash -ec "$(cat "$tmp/verify.sh")" 2>&1)" || got=$?
    if [ "$got" = "$want" ] && [[ "$out" == *"$text"* ]]; then ok "$base $fake -> $text"; else ko "$base $fake : code $got, $out"; fi
  done
done
if jq -e '[.[] | select(.kind == "CiliumNetworkPolicy")] as $p
    | ([$p[] | select(any(.spec.ingress[]?.fromEndpoints[]?; .matchLabels["k8s:io.kubernetes.pod.namespace"] == "cnpg-system"))
        | .spec.endpointSelector.matchLabels["cnpg.io/podRole"]] == ["instance"])
      and ([$p[].spec.egress[]? | select(.toCIDR != null or .toCIDRSet != null)] == [])
      and ([$p[].spec.egress[]?.toEntities[]?] == ["kube-apiserver"])' "$tmp/drill.json" >/dev/null; then
  ok "politique du drill : opérateur vers les instances seules, aucune sortie CIDR"
else
  ko "politique réseau du drill trop large"
fi

# ---- lecture seule stricte
if grep -vE '^RO (--cluster [a-z0-9-]+ )?get ' "$tmp/ro.log" | grep -q .; then
  ko "appel non lecture : $(grep -vE '^RO (--cluster [a-z0-9-]+ )?get ' "$tmp/ro.log" | head -1)"
else
  ok "appels limités à la lecture"
fi
if grep -q 'secret' "$tmp/ro.log"; then ko "lecture de Secret"; else ok "aucune lecture de Secret"; fi
if grep -nE '(^|[^-/.[:alnum:]_])kubectl( |$)|kubectl-rw' "$SCRIPT" | grep -vE '^[0-9]+:\s*#' | grep -q .; then
  ko "le drill appelle kubectl directement"
else
  ok "lecture par kubectl-ro.sh seulement"
fi

[ "$fails" -eq 0 ] || {
  echo "$fails échec(s)" >&2
  exit 1
}
echo "VELERO_RESTORE_DRILL_TEST=PASS"
