#!/usr/bin/env bash
# PLT-693 : scripts/kro-each-ns.sh = `get <ressource> -A -o json` namespace par namespace,
# optio exclu, sans droit cluster-wide. Faux kubectl-ro.sh : aucun cluster.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/kro-each-ns-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "ok   $*"; }
ko() { echo "FAIL $*" >&2; fails=$((fails + 1)); }
cat >"$tmp/kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_LOG"
case "$*" in
  "get namespaces -o json")
    [ -z "${FAKE_NS_FAIL:-}" ] || { echo "forbidden" >&2; exit 1; }
    default='{"items":[{"metadata":{"name":"zeta"}},{"metadata":{"name":"optio"}},{"metadata":{"name":"alpha"}}]}'
    printf '%s\n' "${FAKE_NAMESPACES:-$default}" ;;
  "get pods -n "*" -o json"|"get pods --field-selector status.phase=Running -n "*" -o json")
    args="$*"; ns=${args% -o json}; ns=${ns##* }
    [ "$ns" != "${FAKE_FAIL_NS:-}" ] || { echo "forbidden in $ns" >&2; exit 1; }
    printf '{"items":[{"metadata":{"namespace":"%s","name":"p"}}]}\n' "$ns" ;;
  *) echo "unexpected: $*" >&2; exit 3 ;;
esac
SH
chmod +x "$tmp/kubectl-ro.sh"
run() { # run [VAR=valeur...] ARGS... (variables d'abord, puis arguments du script)
  local envs=()
  while [ "$#" -gt 0 ] && [[ "$1" == [A-Z]*=* ]]; do envs+=("$1"); shift; done
  env KUBECTL_RO_SCRIPT="$tmp/kubectl-ro.sh" FAKE_LOG="$tmp/log" ${envs[@]+"${envs[@]}"} bash "$ROOT/scripts/kro-each-ns.sh" "$@"
}

: >"$tmp/log"
out=$(run pods) && ok "lecture réussie" || ko "lecture en échec"
[ "$(jq -c '[.kind, [.items[].metadata.namespace]]' <<<"$out")" = '["List",["alpha","zeta"]]' ] && ok "items fusionnés, triés par namespace" || ko "fusion : $out"
grep -q -- '-n optio' "$tmp/log" && ko "optio lu" || ok "optio jamais lu"
grep -q -- ' -A' "$tmp/log" && ko "lecture cluster-wide" || ok "aucune lecture -A"

: >"$tmp/log"
out=$(run pods --field-selector status.phase=Running) && grep -qx 'get pods --field-selector status.phase=Running -n alpha -o json' "$tmp/log" &&
  ok "options get transmises" || ko "options : $(cat "$tmp/log")"

rc=0; out=$(run FAKE_FAIL_NS=zeta pods 2>/dev/null) || rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] && ok "un namespace illisible : échec, rien sur stdout" || ko "échec partiel accepté (rc=$rc)"
rc=0; out=$(run FAKE_NS_FAIL=1 pods 2>/dev/null) || rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] && ok "liste des namespaces illisible : échec" || ko "liste illisible (rc=$rc)"
out=$(run FAKE_NAMESPACES='{"items":[{"metadata":{"name":"optio"}}]}' pods) &&
  [ "$(jq -c '.items' <<<"$out")" = '[]' ] && ok "aucun namespace lisible : List vide" || ko "vide : $out"
for bad in "-A" "--all-namespaces" "--all_namespaces" "-n x" "--namespace=x" "-o yaml" "-oyaml" "--output=json"; do
  rc=0
  # shellcheck disable=SC2086
  run pods $bad >/dev/null 2>&1 || rc=$?
  [ "$rc" = 64 ] && ok "refusé : $bad" || ko "accepté : $bad (rc=$rc)"
done

if [ "$fails" -gt 0 ]; then echo "KRO_EACH_NS_TEST=FAIL ($fails)"; exit 1; fi
echo "KRO_EACH_NS_TEST=PASS"
