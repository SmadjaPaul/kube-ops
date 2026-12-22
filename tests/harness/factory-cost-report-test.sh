#!/usr/bin/env bash
# PLT-637 : test hors réseau de scripts/factory-cost-report.sh (liste locale).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$root/scripts/factory-cost-report.sh"
fixture="$root/tests/fixtures/factory-cost-report/tasks.json"
fail() { echo "FACTORY_COST_REPORT=FAIL $*" >&2; exit 1; }
command -v jq >/dev/null || { echo "FACTORY_COST_REPORT=BLOCKED reason=jq_required"; exit 2; }
tmp_empty="${TMPDIR:-/tmp}/fcr-empty.$$"; trap 'rm -f "$tmp_empty"' EXIT
out="$(bash "$script" --input "$fixture" --hours 1000000)" || fail "reason=rc"
has() { grep -Fq -- "$1" <<<"$out" || fail "reason=missing needle=$1"; }
has "| claude-code | 3 | 1 | inconnu | inconnu | inconnu | \$8 | inconnu | inconnu | \$8 |"
has "| pi | 2 | 1 | 165 | ≥ 1000 (1 inconnues) | inconnu | inconnu | 165 | inconnu | inconnu |"
has "| claude-code | \$8 | \$4 | 50 % | 2 |"
has "| pi | inconnu | inconnu | inconnu | 1 |"
has "| autre sans PR mergée | 1 | inconnu | inconnu |"
# Cas mixte : un coût connu et un inconnu dans le même groupe.
jq '. + [{"id":"f","title":"[PLT-6] x","state":"failed","agentType":"claude-code","createdAt":"2026-12-01T00:00:00Z"}]' "$fixture" >"$tmp_empty"
mix="$(bash "$script" --input "$tmp_empty" --hours 1000000)"
grep -Fq "| claude-code | ≥ \$8 (1 inconnues) | ≥ \$4 (1 inconnues) | inconnu | 3 |" <<<"$mix" || fail "reason=mixed"
has "| conflit de PR | 1 | \$3 | inconnu |"
has "| vérification annulée | 1 | \$1 | inconnu |"
has "Dépense réelle (facture du fournisseur) : inconnue"
# Une liste vide ne casse pas le rapport.
echo '[]' >"$tmp_empty"
bash "$script" --input "$tmp_empty" >/dev/null || fail "reason=empty"
# --dump : un faux curl sert la fixture ; le jeton de reporting est lu avant celui du dispatch.
fb="$(mktemp -d)"; printf '#!/usr/bin/env bash\nout=""; while [ "$#" -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done; cp "%s" "$out"; printf 200\n' "$fixture" >"$fb/curl"; chmod +x "$fb/curl"
OPTIO_REPORT_TOKEN=x PATH="$fb:$PATH" bash "$script" --hours 1000000 --dump "$fb/d.json" >/dev/null || fail "reason=dump_run"
cmp -s "$fb/d.json" "$fixture" || fail "reason=dump_content"
# Hôte de l'API : sans adresse (travail planifié), le service du cluster ; ni ~/.curlrc ni proxy.
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/calls"\nout=""; while [ "$#" -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done; cp "%s" "$out"; printf 200\n' "$fb" "$fixture" >"$fb/curl"
for url in "" http://optio-api:4000 http://127.0.0.1:4000 http://localhost:14000; do
  : >"$fb/calls"
  OPTIO_API_URL="$url" OPTIO_REPORT_TOKEN=x PATH="$fb:$PATH" bash "$script" --hours 1000000 >/dev/null || fail "reason=api_host url=$url"
  grep -Fq "${url:-http://optio-api.optio.svc.cluster.local:4000}/api/tasks" "$fb/calls" || fail "reason=api_url url=$url"
  if grep -Ev '^-q --noproxy \* ' "$fb/calls"; then fail "reason=proxy_not_disabled"; fi
done
: >"$fb/calls"
for url in https://api.example.com http://optio-api:4000@example.com http://127.0.0.1.example.com:4000; do
  rc=0; OPTIO_REPORT_TOKEN=x PATH="$fb:$PATH" bash "$script" --api-url "$url" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 2 && ! -s "$fb/calls" ]] || fail "reason=host_not_refused url=$url rc=$rc"
done
rm -rf "$fb"
# Usage : option inconnue = code 2 ; jeton absent hors --input = code 2.
rc=0; bash "$script" --nope >/dev/null 2>&1 || rc=$?; [[ "$rc" == 2 ]] || fail "reason=usage rc=$rc"
rc=0; env -u OPTIO_API_TOKEN -u OPTIO_REPORT_TOKEN bash "$script" >/dev/null 2>&1 || rc=$?; [[ "$rc" == 2 ]] || fail "reason=token rc=$rc"
echo "FACTORY_COST_REPORT=PASS cases=14"
