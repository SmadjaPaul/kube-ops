#!/usr/bin/env bash
# Précontrôle de sauvegarde Velero du jour pour fleet-mysql-fast (PLT-606).
# Hors ligne : faux kubectl-ro.sh (KUBECTL_RO_SCRIPT) + fixtures JSON.
# Vérifie le verdict (PASS quand le Backup du jour est Completed) et l'absence
# de toute mutation : le wrapper journalise chaque appel et doit rester en lecture.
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
resource=""
selector=""
prev=""
want_resource=0
for a in "$@"; do
  case "$prev" in
    -l|--selector) selector="$a" ;;
  esac
  case "$a" in
    get) want_resource=1 ;;
    -*) ;;
    *) if [ "$want_resource" = 1 ]; then resource="$a"; want_resource=0; fi ;;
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
  key="${selector%%=*}"
  val="${selector#*=}"
  jq --arg k "$key" --arg v "$val" \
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

write_schedules() { # $1 = "fleet" (schedule fleet présent) ou "other"
  if [ "$1" = "fleet" ]; then
    jq -n '{
      "apiVersion":"velero.io/v1","kind":"ScheduleList",
      "items":[
        {"metadata":{"name":"velero-daily-fleet","namespace":"velero"},
         "spec":{"schedule":"35 2 * * *","template":{"includedNamespaces":["fleet"],
           "includedResources":["*"],"defaultVolumesToFsBackup":true,"storageLocation":"r2"}}},
        {"metadata":{"name":"velero-daily-media","namespace":"velero"},
         "spec":{"schedule":"0 3 * * *","template":{"includedNamespaces":["media"]}}}
      ]}' >"$fix/schedules.json"
  else
    jq -n '{
      "apiVersion":"velero.io/v1","kind":"ScheduleList",
      "items":[
        {"metadata":{"name":"velero-daily-media","namespace":"velero"},
         "spec":{"schedule":"0 3 * * *","template":{"includedNamespaces":["media"]}}}
      ]}' >"$fix/schedules.json"
  fi
}

write_backups() { # $1 = "today-ok" | "today-failed" | "yesterday-only" | "none"
  case "$1" in
    today-ok)
      jq -n --arg t "$today" --arg y "$yesterday" '{
        "apiVersion":"velero.io/v1","kind":"BackupList","items":[
          {"metadata":{"name":("velero-daily-fleet-"+($t|gsub("-";""))+"023500"),
            "namespace":"velero","labels":{"velero.io/schedule-name":"velero-daily-fleet"}},
           "status":{"phase":"Completed","startTimestamp":($t+"T02:35:00Z"),
             "completionTimestamp":($t+"T03:24:00Z")}},
          {"metadata":{"name":("velero-daily-fleet-"+($y|gsub("-";""))+"023500"),
            "namespace":"velero","labels":{"velero.io/schedule-name":"velero-daily-fleet"}},
           "status":{"phase":"Completed","startTimestamp":($y+"T02:35:00Z"),
             "completionTimestamp":($y+"T03:24:00Z")}},
          {"metadata":{"name":("velero-daily-media-"+($t|gsub("-";""))+"030000"),
            "namespace":"velero","labels":{"velero.io/schedule-name":"velero-daily-media"}},
           "status":{"phase":"Completed","startTimestamp":($t+"T03:00:00Z"),
             "completionTimestamp":($t+"T03:30:00Z")}}
        ]}' >"$fix/backups.json"
      ;;
    today-failed)
      jq -n --arg t "$today" '{
        "apiVersion":"velero.io/v1","kind":"BackupList","items":[
          {"metadata":{"name":("velero-daily-fleet-"+($t|gsub("-";""))+"023500"),
            "namespace":"velero","labels":{"velero.io/schedule-name":"velero-daily-fleet"}},
           "status":{"phase":"Failed","startTimestamp":($t+"T02:35:00Z"),
             "completionTimestamp":($t+"T02:41:00Z")}}
        ]}' >"$fix/backups.json"
      ;;
    yesterday-only)
      jq -n --arg y "$yesterday" '{
        "apiVersion":"velero.io/v1","kind":"BackupList","items":[
          {"metadata":{"name":("velero-daily-fleet-"+($y|gsub("-";""))+"023500"),
            "namespace":"velero","labels":{"velero.io/schedule-name":"velero-daily-fleet"}},
           "status":{"phase":"Completed","startTimestamp":($y+"T02:35:00Z"),
             "completionTimestamp":($y+"T03:24:00Z")}}
        ]}' >"$fix/backups.json"
      ;;
    none) echo '{"items":[]}' >"$fix/backups.json" ;;
  esac
}

write_pvb() { # $1 = nom du backup couvert
  jq -n --arg b "$1" --arg pvc "$FLEET_PVC" --arg ns "$FLEET_NS" '{
    "apiVersion":"velero.io/v1beta1","kind":"PodVolumeBackupList","items":[
      {"metadata":{"name":"pvb-1","namespace":"velero","labels":{
        "velero.io/backup-name":$b,"velero.io/pvc-name":$pvc,"velero.io/pvc-namespace":$ns}},
       "status":{"phase":"Completed"}}
    ]}' >"$fix/podvolumebackups.json"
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
write_schedules fleet
write_backups today-ok
write_pvb "$today_backup"
run_case completed 0 "PRECHECK=PASS"
run_case completed 0 "FLEET_MYSQL_BACKUP=$today_backup"
run_case completed 0 "FLEET_MYSQL_BACKUP_PHASE=Completed"
run_case completed 0 "FLEET_MYSQL_BACKUP_DATE=$today"
run_case completed 0 "FLEET_MYSQL_BACKUP_SCHEDULE=velero-daily-fleet"

# 2. Aucun Backup du jour -> absence signalée
write_backups yesterday-only
write_pvb "velero-daily-fleet-${yesterday//-/}023500"
run_case absent 1 "PRECHECK=FAIL"
run_case absent 1 "FLEET_MYSQL_BACKUP=absent"

# 3. Backup du jour dans un état non Completed -> FAIL
write_backups today-failed
write_pvb "$today_backup"
run_case not-completed 1 "PRECHECK=FAIL"
run_case not-completed 1 "FLEET_MYSQL_BACKUP_PHASE=Failed"

# 4. Aucun Schedule ne couvre le namespace fleet -> FAIL
write_schedules other
write_backups today-ok
run_case no-schedule 1 "PRECHECK=FAIL"

# 5. --date : le Backup du jour demandé est Completed -> PASS
write_schedules fleet
write_backups yesterday-only
run_case date-override 0 "PRECHECK=PASS" --date "$yesterday"
run_case date-override 0 "FLEET_MYSQL_BACKUP_DATE=$yesterday" --date "$yesterday"

# 6. Lecture impossible -> BLOCKED
write_schedules fleet
write_backups none
rm -f "$fix/schedules.json"
run_case unreadable 2 "PRECHECK=BLOCKED"
write_schedules fleet

# ---- aucune mutation : lecture seule stricte
if grep -vE '^RO (--cluster [a-z0-9-]+ )?get ' "$tmp/ro.log" | grep -q .; then
  ko "appel non lecture : $(grep -vE '^RO (--cluster [a-z0-9-]+ )?get ' "$tmp/ro.log" | head -1)"
else
  ok "appels limités à la lecture"
fi
if grep -q 'secret' "$tmp/ro.log"; then
  ko "lecture de Secret"
else
  ok "aucune lecture de Secret"
fi
if grep -q 'kubectl-rw.sh' "$ROOT/$SCRIPT"; then
  ko "le précontrôle passe par le chemin d'écriture"
else
  ok "aucun chemin d'écriture"
fi
if grep -nE '(^|[^-/.[:alnum:]_])kubectl( |$)' "$ROOT/$SCRIPT" | grep -vE '^[0-9]+:\s*#' | grep -q .; then
  ko "le précontrôle appelle kubectl directement"
else
  ok "lecture par kubectl-ro.sh seulement"
fi

[ "$fails" -eq 0 ] || {
  echo "$fails échec(s)" >&2
  exit 1
}
echo "FLEET_MYSQL_BACKUP_PRECHECK_TEST=PASS"
