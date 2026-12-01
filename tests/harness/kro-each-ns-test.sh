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
    default='{"items":[{"metadata":{"name":"zeta"}},{"metadata":{"name":"optio"}},{"metadata":{"name":"kube-public"}},{"metadata":{"name":"kube-node-lease"}},{"metadata":{"name":"alpha"}}]}'
    [ -z "${FAKE_NS_EMPTY_OUT:-}" ] || { echo '{}'; exit 0; }
    printf '%s\n' "${FAKE_NAMESPACES:-$default}" ;;
  "get pods -n "*" -o json"|"get pods --field-selector status.phase=Running -n "*" -o json")
    args="$*"; ns=${args% -o json}; ns=${ns##* }
    [ "$ns" != "${FAKE_FAIL_NS:-}" ] || { echo "forbidden in $ns" >&2; exit 1; }
    [ "$ns" != "${FAKE_EMPTY_NS:-}" ] || exit 0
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
grep -qE -- '-n kube-(public|node-lease) ' "$tmp/log" && ko "kube-public ou kube-node-lease lu (aucun view)" || ok "kube-public et kube-node-lease jamais lus"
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
rc=0; out=$(run FAKE_NAMESPACES='{"items":[]}' pods 2>/dev/null) || rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] && ok "liste de namespaces vide : échec" || ko "liste vide acceptée (rc=$rc)"
rc=0; out=$(run FAKE_NAMESPACES='' FAKE_NS_EMPTY_OUT=1 pods 2>/dev/null) || rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] && ok "liste de namespaces sans .items : échec" || ko "liste sans .items acceptée (rc=$rc)"
rc=0; out=$(run FAKE_EMPTY_NS=zeta pods 2>"$tmp/err") || rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] && grep -q 'zeta' "$tmp/err" && ok "sortie vide avec rc=0 : échec nommé (zeta)" || ko "sortie vide acceptée (rc=$rc)"
: >"$tmp/log"
out=$(run FAKE_NAMESPACES='{"items":[{"metadata":{"name":"alpha"},"status":{"phase":"Active"}},{"metadata":{"name":"gone"},"status":{"phase":"Terminating"}}]}' pods 2>"$tmp/err") &&
  [ "$(jq -c '[.items[].metadata.namespace]' <<<"$out")" = '["alpha"]' ] && ! grep -q -- '-n gone' "$tmp/log" && grep -q 'gone ignoré' "$tmp/err" &&
  ok "namespace en suppression ignoré et nommé" || ko "Terminating : $out / $(cat "$tmp/err")"

for bad in "-A" "--all-namespaces" "--all_namespaces" "-n x" "--namespace=x" "-o yaml" "-oyaml" "--output=json"; do
  rc=0
  # shellcheck disable=SC2086
  run pods $bad >/dev/null 2>&1 || rc=$?
  [ "$rc" = 64 ] && ok "refusé : $bad" || ko "accepté : $bad (rc=$rc)"
done

# Appelants : la session kubectl-ro (une préflight) est ouverte avant toute lecture par
# namespace, sinon chaque namespace refait une préflight et une erreur avalée devient un faux FAIL.
for f in scripts/runtime-inventory.sh scripts/cluster-reality.sh scripts/runtime-smoke.sh scripts/backup-audit.sh; do
  sess=$(grep -n 'kro_session_begin "' "$ROOT/$f" | head -1 | cut -d: -f1)
  first=$(grep -nE '^[^#]*(kro_each_ns |kro-each-ns\.sh)' "$ROOT/$f" | head -1 | cut -d: -f1)
  [ -n "$sess" ] && [ -n "$first" ] && [ "$sess" -lt "$first" ] && ok "$f : session avant la première lecture par namespace" ||
    ko "$f : session ($sess) après la lecture par namespace ($first)"
done

if [ "$fails" -gt 0 ]; then echo "KRO_EACH_NS_TEST=FAIL ($fails)"; exit 1; fi
echo "KRO_EACH_NS_TEST=PASS"
