#!/usr/bin/env bash
# Précontrôle de sauvegarde Velero du jour pour fleet-mysql-fast (PLT-606).
# Hors ligne : faux kubectl-ro.sh (KUBECTL_RO_SCRIPT) + fixtures JSON.
# Couvre le verdict (PASS quand le Backup du jour est Completed) et l'absence de
# toute mutation : le wrapper journalise chaque appel et doit rester en lecture.
# Usage : bash tests/harness/fleet-mysql-backup-precheck-test.sh
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"
SCRIPT="scripts/fleet-mysql-backup-precheck.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/fleet-mysql-backup-precheck.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "ok   $*"; }
ko() { echo "FAIL $*" >&2; fails=$((fails + 1)); }

FLEET_NS=fleet
FLEET_PVC=data-fleet-mysql-fast-0
today=$(date -u +%Y-%m-%d)
yesterday=$(jq -nr --arg d "${today}T00:00:00Z" '($d|fromdateiso8601)-86400|strftime("%Y-%m-%d")')
today_backup="velero-daily-fleet-${today//-/}023500"

[ -f "$SCRIPT" ] || {
  echo "ASSERTION_FAILED script absent : $SCRIPT" >&2
  exit 1
}

# ---- faux kubectl-ro.sh : journalise les appels, sert les fixtures, honore -l
mkdir -p "$tmp/bin"
cat >"$tmp/kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
echo "RO $*" >>"${FAKE_LOG:?}"
resource=""; selector=""; prev=""; want=0
for a in "$@"; do
  case "$prev" in
    -l | --selector) selector="$a" ;;
  esac
  case "$a" in
    get) want=1 ;;
    -*) ;;
    *) if [ "$want" = 1 ]; then resource="$a"; want=0; fi ;;
  esac
  prev="$a"
done
case "$resource" in
  schedules.velero.io) file="$FIXTURE_DIR/schedules.json" ;;
  backups.velero.io) file="$FIXTURE_DIR/backups.json" ;;
  podvolumebackups.velero.io) file="$FIXTURE_DIR/podvolumebackups.json" ;;
  *) file="$FIXTURE_DIR/empty.json" ;;
esac
[ -f "$file" ] || {
  echo "fake: fixture absente ($resource)" >&2
  exit 3
}
if [ -n "$selector" ]; then
  jq --arg k "${selector%%=*}" --arg v "${selector#*=}" \
    '{items: [.items[]? | select((.metadata.labels[$k] // "") == $v)]}' "$file"
else
  cat "$file"
fi
SH
chmod +x "$tmp/kubectl-ro.sh"

# ---- fixtures
fix="$tmp/fixtures"
mkdir -p "$fix"
echo '{"items":[]}' >"$fix/empty.json"

sched() { # $1 = fleet (Schedule fleet présent) | other
  jq -n --arg keep "$1" '{
    apiVersion:"velero.io/v1",kind:"ScheduleList",
    items:[
      {metadata:{name:"velero-daily-fleet",namespace:"velero"},
       spec:{schedule:"35 2 * * *",template:{includedNamespaces:["fleet"],includedResources:["*"],
         defaultVolumesToFsBackup:true,storageLocation:"r2"}}},
      {metadata:{name:"velero-daily-media",namespace:"velero"},
       spec:{schedule:"0 3 * * *",template:{includedNamespaces:["media"]}}}
    ] | map(select($keep == "fleet" or .metadata.name != "velero-daily-fleet"))}' >"$fix/schedules.json"
}

backups() { # $1 = ok | failed | yesterday | none
  jq -n --arg mode "$1" --arg t "$today" --arg y "$yesterday" '
    def bak($sched; $day; $phase):
      {metadata:{name:($sched+"-"+($day|gsub("-";""))+"023500"),namespace:"velero",
        labels:{"velero.io/schedule-name":$sched}},
       status:{phase:$phase,startTimestamp:($day+"T02:35:00Z"),completionTimestamp:($day+"T03:24:00Z")}};
    [(if ($mode=="ok" or $mode=="failed") then
        bak("velero-daily-fleet";$t;(if $mode=="failed" then "Failed" else "Completed" end)) else empty end),
     (if ($mode=="ok" or $mode=="yesterday") then bak("velero-daily-fleet";$y;"Completed") else empty end),
     (if $mode=="ok" then bak("velero-daily-media";$t;"Completed") else empty end)]
    | {apiVersion:"velero.io/v1",kind:"BackupList",items:.}' >"$fix/backups.json"
}

pvb() { # $1 = nom du Backup couvert, $2 = with-pvc (défaut) | without-pvc
  # Forme réelle de Velero 1.x (relevée le 2026-12-01 sur
  # velero-daily-fleet-20261201023528, PLT-600) : le nom du PVC est une
  # ANNOTATION velero.io/pvc-name, le namespace est spec.pod.namespace ; les
  # labels ne portent que backup-name, backup-uid et pvc-uid. Les volumes
  # emptyDir (tmp, run) n'ont ni annotation ni pvc-uid.
  jq -n --arg b "$1" --arg mode "${2:-with-pvc}" --arg pvc "$FLEET_PVC" --arg ns "$FLEET_NS" '
    def item($name; $vol; $ann; $extra):
      {metadata:{name:$name,namespace:"velero",
        labels:({"velero.io/backup-name":$b,"velero.io/backup-uid":"u-1"} + $extra),
        annotations:$ann},
       spec:{pod:{kind:"Pod",name:"fleet-mysql-fast-0",namespace:$ns},volume:$vol},
       status:{phase:"Completed"}};
    {apiVersion:"velero.io/v1",kind:"PodVolumeBackupList",
     items:[item("pvb-tmp";"tmp";{};{}),
            (if $mode == "with-pvc" then
               item("pvb-data";"data";{"velero.io/pvc-name":$pvc};{"velero.io/pvc-uid":"p-1"})
             else empty end)]}' \
    >"$fix/podvolumebackups.json"
}

# ---- cas de test
run_case() { # $1 = nom, $2 = rc attendu, $3 = marqueur stdout attendu ; suite = args
  local name="$1" want_rc="$2" want="$3"
  shift 3
  local out="$tmp/$name.out" err="$tmp/$name.err" rc=0
  FIXTURE_DIR="$fix" FAKE_LOG="$tmp/ro.log" KUBECTL_RO_SCRIPT="$tmp/kubectl-ro.sh" \
    bash "$ROOT/$SCRIPT" "$@" >"$out" 2>"$err" || rc=$?
  if [ "$rc" = "$want_rc" ]; then ok "$name : rc=$rc"; else ko "$name : rc=$rc attendu=$want_rc"; fi
  if grep -qF "$want" "$out"; then ok "$name : $want"; else ko "$name : '$want' absent : $(tr '\n' ' ' <"$out")"; fi
}

# 1. Backup du jour Completed -> PASS
sched fleet
backups ok
pvb "$today_backup"
run_case completed 0 "PRECHECK=PASS"
run_case completed 0 "FLEET_MYSQL_BACKUP=$today_backup"
run_case completed 0 "FLEET_MYSQL_BACKUP_PHASE=Completed"
run_case completed 0 "FLEET_MYSQL_BACKUP_DATE=$today"
run_case completed 0 "FLEET_MYSQL_BACKUP_SCHEDULE=velero-daily-fleet"
# PLT-600 : le PVC est reconnu par l'annotation velero.io/pvc-name.
run_case completed 0 "FLEET_MYSQL_PVC_BACKUP=Completed"

# 1b. Backup du jour Completed sans PodVolumeBackup du PVC -> PASS, PVC absent
pvb "$today_backup" without-pvc
run_case pvc-absent 0 "FLEET_MYSQL_PVC_BACKUP=absent"

# 2. Aucun Backup du jour -> absence signalée
backups yesterday
run_case absent 1 "PRECHECK=FAIL"
run_case absent 1 "FLEET_MYSQL_BACKUP=absent"

# 3. Backup du jour dans un état non Completed -> FAIL
backups failed
pvb "$today_backup"
run_case not-completed 1 "PRECHECK=FAIL"
run_case not-completed 1 "FLEET_MYSQL_BACKUP_PHASE=Failed"

# 4. Aucun Schedule ne couvre le namespace fleet -> FAIL
sched other
backups ok
run_case no-schedule 1 "PRECHECK=FAIL"

# 5. --date : le Backup du jour demandé est Completed -> PASS
sched fleet
backups yesterday
run_case date-override 0 "PRECHECK=PASS" --date "$yesterday"
run_case date-override 0 "FLEET_MYSQL_BACKUP_DATE=$yesterday" --date "$yesterday"

# 6. Lecture impossible -> BLOCKED
sched fleet
backups none
rm -f "$fix/schedules.json"
run_case unreadable 2 "PRECHECK=BLOCKED"

# ---- aucune mutation : lecture seule stricte
if grep -vE '^RO (--cluster [a-z0-9-]+ )?get ' "$tmp/ro.log" | grep -q .; then
  ko "appel non lecture : $(grep -vE '^RO (--cluster [a-z0-9-]+ )?get ' "$tmp/ro.log" | head -1)"
else
  ok "appels limités à la lecture"
fi
no_match() { # $1 = motif, $2 = fichier, $3 = message
  if grep -q "$1" "$2"; then ko "$3"; else ok "$3"; fi
}
no_match 'secret' "$tmp/ro.log" "aucune lecture de Secret"
no_match 'kubectl-rw.sh' "$ROOT/$SCRIPT" "aucun chemin d'écriture"
if grep -nE '(^|[^-/.[:alnum:]_])kubectl( |$)' "$ROOT/$SCRIPT" | grep -vE '^[0-9]+:\s*#' | grep -q .; then
  ko "le précontrôle appelle kubectl directement"
else
  ok "lecture par kubectl-ro.sh seulement"
fi

# PLT-1074 : moins d'écritures au repos, sans affaiblir la durabilité.
MANIFEST="$ROOT/k8s/optional/fleet/mysql.yaml"
if grep -qE '^ +- --innodb-idle-flush-pct=0$' "$MANIFEST"; then
  ok "pas de vidage InnoDB au repos"
else
  ko "--innodb-idle-flush-pct=0 absent"
fi
if grep -qE '^ +- --(sync.binlog=0|skip.innodb.doublewrite|innodb.doublewrite=(0|OFF))' "$MANIFEST"; then
  ko "doublewrite ou sync_binlog affaibli"
else
  ok "doublewrite et sync_binlog non affaiblis"
fi

[ "$fails" -eq 0 ] || {
  echo "$fails échec(s)" >&2
  exit 1
}
echo "FLEET_MYSQL_BACKUP_PRECHECK_TEST=PASS"
