#!/usr/bin/env bash
# PLT-722 : test de l'audit statique de la qualité de préparation des tickets.
#
# Le test joue scripts/optio/ticket-quality-audit.py sur un export synthétique : un
# ticket bien préparé ne donne aucun constat ; un ticket sans ligne « Dépôt: » admis,
# sans preuve de fin, bloqué par une dépendance inconnue ou archivée, terminé sous
# verrou ou réparti en sous-tickets donne le constat attendu ; la sortie structurée du
# dispatch (selection.skipped) est reprise telle quelle. Un lot enveloppé dans un objet
# « issues » ou dans l'enveloppe GraphQL est lu ; un lot dont la forme ne permet pas de
# lire les tickets est refusé, jamais rendu comme un lot vide.
#
# Lecture seule, aucun accès cluster, aucun appel réseau, aucune écriture dans le
# dépôt : mktemp, aucun port fixe.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/ticket-quality-audit.py"
bash_list="$repo_root/scripts/check-bash-tests.list"

command -v jq >/dev/null || { echo "OPTIO_TICKET_QUALITY_AUDIT=BLOCKED reason=jq_required"; exit 2; }
command -v python3 >/dev/null || { echo "OPTIO_TICKET_QUALITY_AUDIT=BLOCKED reason=python3_required"; exit 2; }

fail() {
  echo "OPTIO_TICKET_QUALITY_AUDIT=FAIL $*" >&2
  exit 1
}

[[ -f "$script" ]] || fail "reason=missing_script path=$script"

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/optio-ticket-quality-audit-test.sh' "$bash_list" || fail "reason=not_listed"

# Aucun appel réseau : l'audit ne lit que le fichier d'entrée.
if grep -vE '^[[:space:]]*#' "$script" |
   grep -qE '(^|[^[:alnum:]_])(curl|wget|nc|ncat|ssh|scp)([^[:alnum:]_]|$)|https?://'; then
  fail "reason=network_call_detected"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/input.json" <<'JSON'
{
  "repos": ["kube-ops", "website"],
  "issues": [
    {"identifier": "PLT-901", "description": "Contexte.\n\nDépôt: kube-ops\n\nCritère de fin : le test passe.\n\nNiveau : STATIC\n", "state": {"type": "unstarted"}, "labels": {"nodes": [{"name": "wip:optio"}]}},
    {"identifier": "PLT-902", "description": "Contexte, sans dépôt ni critère.\n", "state": {"type": "backlog"}},
    {"identifier": "PLT-903", "description": "Contexte.\n\nDépôt: kube-ops-legacy\n\nCritère de fin : fini.\n", "state": {"type": "unstarted"}},
    {"identifier": "PLT-904", "description": "Contexte.\n\nDépôt: kube-ops\n\nCritère de fin : fini.\n", "state": {"type": "unstarted"}, "relations": {"nodes": [{"type": "blockedBy", "relatedIssue": {"identifier": "PLT-800", "state": {"type": "completed"}, "archived": true}}]}},
    {"identifier": "PLT-905", "description": "Contexte.\n\nDépôt: kube-ops\n\nCritère de fin : fini.\n", "state": {"type": "unstarted"}, "relations": {"nodes": [{"type": "blockedBy", "relatedIssue": {"identifier": "PLT-801"}}]}},
    {"identifier": "PLT-906", "description": "Contexte.\n\nDépôt: kube-ops\n\nCritère de fin : fini.\n", "state": {"type": "completed", "name": "Done"}, "labels": {"nodes": [{"name": "wip:optio"}]}},
    {"identifier": "PLT-907", "description": "Contexte.\n\nDépôt: kube-ops\n\nCritère de fin : fini.\n", "state": {"type": "unstarted"}, "relations": {"nodes": [{"type": "blockedBy", "relatedIssue": {"identifier": "PLT-802", "state": {"type": "completed"}}}]}},
    {"identifier": "PLT-908", "description": "Contexte.\n\nDépôt: kube-ops\n\nNiveau : STATIQUE\n", "state": {"type": "unstarted"}},
    {"identifier": "PLT-909", "description": "Contexte.\n\nDépôt: kube-ops\n\nCritère de fin : fini.\n", "state": {"type": "unstarted"}, "children": {"nodes": [{"identifier": "PLT-903", "state": {"type": "unstarted"}}]}},
    {"identifier": "PLT-910", "description": "Dépôt: kube-ops\n\nDépôt: website\n\nCritère de fin : fini.\n", "state": {"type": "unstarted"}},
    {"identifier": "PLT-911", "description": "Contexte.\n\nDépôt: Atlas\n\nCritère de fin : fini.\n", "state": {"type": "unstarted"}},
    {"identifier": "PLT-912", "description": "Contexte.\n\nDépôt: kube-ops\n\nCritère de fin : fini.\n", "state": {"type": "unstarted"}, "relations": {"nodes": [{"type": "blockedBy", "relatedIssue": {"identifier": "PLT-803", "state": {"type": "backlog"}, "archivedAt": "2026-01-02T00:00:00.000Z"}}]}}
  ],
  "selection": {"skipped": [{"id": "PLT-903", "reason": "description sans ligne Dépôt reconnue",
                              "rule": "dépôt absent", "motif": ""}]}
}
JSON

report="$tmp/out.json"
python3 "$script" --input "$tmp/input.json" >"$report" || fail "reason=script_failed"

# Constats attendus : issue | code | gravité | nombre (* = aucun constat du tout).
while IFS='|' read -r issue code gravite expected; do
  [[ -n "$issue" ]] || continue
  if [ "$code" = "*" ]; then
    got="$(jq -r --arg i "$issue" '[.findings[] | select(.issue == $i)] | length' "$report")"
  else
    got="$(jq -r --arg i "$issue" --arg c "$code" --arg g "$gravite" \
      '[.findings[] | select(.issue == $i and .code == $c and .gravite == $g)] | length' "$report")"
  fi
  [ "$got" = "$expected" ] ||
    fail "reason=unexpected_finding issue=$issue code=$code gravite=$gravite expected=$expected got=$got"
done <<'CASES'
PLT-901|*||0
PLT-901|preuve-fin-niveau-inconnu|defaut|0
PLT-902|depot-absent|defaut|1
PLT-902|preuve-fin-absente|information|1
PLT-903|depot-absent|defaut|1
PLT-903|depot-non-admis|defaut|0
PLT-904|dependance-archivée|information|1
PLT-904|dependance-bloquante|information|0
PLT-905|dependance-etat-inconnu|defaut|1
PLT-905|dependance-archivée|information|0
PLT-906|verrou-incoherent|defaut|1
PLT-907|*||0
PLT-908|preuve-fin-niveau-inconnu|defaut|1
PLT-908|preuve-fin-absente|information|0
PLT-909|perimetre-reparti|information|1
PLT-910|depot-ambigu|defaut|1
PLT-911|depot-non-admis|defaut|1
PLT-912|dependance-archivée|defaut|1
PLT-912|dependance-bloquante|information|0
CASES

# Les compteurs rendent compte des constats.
jq -e '(.issues == 12)
       and (.counts.defaut == ([.findings[] | select(.gravite == "defaut")] | length))
       and (.counts.information == ([.findings[] | select(.gravite == "information")] | length))
       and (.counts.par_code["depot-absent"] == 2)' "$report" >/dev/null || fail "reason=inconsistent_counts"

# Le motif repris du dispatch est dit comme tel.
jq -e '[.findings[] | select(.issue == "PLT-903" and .code == "depot-absent")
        | .detail | test("dispatch")] | all' "$report" >/dev/null || fail "reason=selection_not_reused issue=PLT-903"

# Sortie stable : deux exécutions donnent le même octet.
python3 "$script" --input "$tmp/input.json" >"$tmp/out2.json" 2>/dev/null || fail "reason=script_failed_on_second_run"
cmp -s "$report" "$tmp/out2.json" || fail "reason=unstable_output"

# --strict : code 1 avec un défaut, code 0 sans.
rc=0; python3 "$script" --input "$tmp/input.json" --strict >/dev/null 2>&1 || rc=$?
[ "$rc" = "1" ] || fail "reason=strict_did_not_fail rc=$rc"
jq -n '{issues: [{identifier: "PLT-901", "description": "Dépôt: kube-ops\n\nCritère de fin : fini.\n", "state": {"type": "unstarted"}}]}' >"$tmp/clean.json"
rc=0; python3 "$script" --input "$tmp/clean.json" --strict >/dev/null 2>&1 || rc=$?
[ "$rc" = "0" ] || fail "reason=strict_failed_on_clean_input rc=$rc"

# Un lot enveloppé est lu, pas ignoré : un rapport vide ne vaut pas « lot relu ».
for shape in '{"issues": {"nodes": [{"identifier": "PLT-920", "description": "sans dépôt\n", "state": {"type": "unstarted"}}]}}' \
              '{"data": {"issues": {"nodes": [{"identifier": "PLT-921", "description": "sans dépôt\n", "state": {"type": "unstarted"}}]}}}'; do
  printf '%s' "$shape" >"$tmp/shape.json"
  python3 "$script" --input "$tmp/shape.json" >"$tmp/shape-report.json" || fail "reason=script_failed_on_wrapped_issues"
  jq -e '(.issues == 1) and ([.findings[] | select(.code == "depot-absent" and .gravite == "defaut")] | length == 1)' "$tmp/shape-report.json" >/dev/null || fail "reason=wrapped_issues_not_read"
  rc=0; python3 "$script" --input "$tmp/shape.json" --strict >/dev/null 2>&1 || rc=$?
  [ "$rc" = "1" ] || fail "reason=strict_did_not_flag_wrapped_issues rc=$rc"
done

# Une entrée illisible ou un lot qu'on ne sait pas lire est refusé, pas deviné.
printf '{' >"$tmp/broken.json"
printf '{"issues": {"unexpected": []}}' >"$tmp/unreadable.json"
printf '{"repos": ["kube-ops"]}' >"$tmp/no-issues.json"
for bad in absent broken unreadable no-issues; do
  rc=0; python3 "$script" --input "$tmp/$bad.json" >/dev/null 2>&1 || rc=$?
  [ "$rc" = "2" ] || fail "reason=input_not_refused file=$bad rc=$rc"
done

echo "OPTIO_TICKET_QUALITY_AUDIT=PASS findings=$(jq -r '.findings | length' "$report")"
