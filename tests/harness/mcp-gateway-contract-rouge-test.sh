#!/usr/bin/env bash
# Prouve que le job CI `passerelle-mcp` devient rouge : garde perdue, meme jeton pour deux personnes, passerelle absente, ou binaire different.
#   bash tests/harness/mcp-gateway-contract-rouge-test.sh
# Les cas « garde perdue » et « meme jeton » demandent la vraie passerelle (AGENTGATEWAY_BIN) et jq ; les autres se jouent partout.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
contract=$PWD/tests/harness/mcp-gateway-contract-test.sh
app=k8s/applications/platform/mcp-gateway
work=$(mktemp -d "${TMPDIR:-/tmp}/passerelle-rouge.XXXXXX")
trap 'rm -rf "$work"' EXIT
failed=0
sortie=$work/sortie

# attendre <cas> <code> <motif de sortie> <commande...>
attendre() {
  local case=$1 wanted=$2 pattern=$3 rc=0
  shift 3
  "$@" >"$sortie" 2>&1 || rc=$?
  if [[ $rc == "$wanted" ]] && grep -Eq -- "$pattern" "$sortie"; then
    echo "PASS $case"
  else
    echo "FAIL $case code=$rc attendu=$wanted" >&2
    failed=1
  fi
}

attendre "sans binaire, hors CI" 0 '=NOT_TESTED reason=binaire_absent' env AGENTGATEWAY_REQUIRED= AGENTGATEWAY_BIN= bash "$contract"
attendre "sans binaire, job CI" 1 '=NOT_TESTED reason=binaire_absent' env AGENTGATEWAY_REQUIRED=1 AGENTGATEWAY_BIN= bash "$contract"
cat >"$work/autre" <<'SH'
#!/bin/sh
echo '{"version": "0.0.0"}'
SH
chmod +x "$work/autre"
attendre "autre version, job CI" 1 '=NOT_TESTED reason=version_0.0.0_differente' \
  env AGENTGATEWAY_REQUIRED=1 AGENTGATEWAY_BIN="$work/autre" bash "$contract"

# Installation, dans une copie : somme differente de celle epinglee, puis image deployee d'une autre version.
mkdir -p "$work/depot/scripts" "$work/depot/$app" "$work/bin"
cp scripts/ci-install-agentgateway.sh "$work/depot/scripts/"
cp "$app/deployment.yaml" "$work/depot/$app/"
cat >"$work/bin/curl" <<'SH'
#!/bin/sh
while [ "$1" != -fsSLo ]; do shift; done
echo autre >"$2"
SH
chmod +x "$work/bin/curl"
installer=(env PATH="$work/bin:$PATH" bash "$work/depot/scripts/ci-install-agentgateway.sh" "$work/installe")
attendre "somme differente" 2 'sha256 different' "${installer[@]}"
sed 's#agentgateway:v[0-9.]*@#agentgateway:v0.0.0@#' "$app/deployment.yaml" >"$work/depot/$app/deployment.yaml"
attendre "image deployee differente" 2 "n'est pas la version deployee" "${installer[@]}"
[[ ! -e $work/installe ]] || { echo "FAIL binaire refuse mais installe" >&2; failed=1; }

# Les quatre cas qui rejouent le contrat avec la vraie passerelle (environ 5 min chacun) tournent ensemble,
# chacun avec sa propre sortie : les mêmes quatre preuves, le même verdict, au plus long des quatre.
cas_garde_perdue() {
  # Garde perdue : la vraie passerelle recoit la configuration de la route engineering sans ses gardes MCP.
  cat >"$work/sans-gardes" <<'SH'
#!/bin/sh
if [ "$1" = -f ] && [ "$(basename "$2")" = engineering.json ]; then
  jq 'del(.. | objects | .mcpGuardrails)' "$2" >"$2.sans-gardes" || exit 3
  exec "$VRAIE_PASSERELLE" -f "$2.sans-gardes"
fi
exec "$VRAIE_PASSERELLE" "$@"
SH
  chmod +x "$work/sans-gardes"
  attendre "garde perdue" 1 '^FAIL engineering code=L[1-9][0-9]*$' \
    env VRAIE_PASSERELLE="$AGENTGATEWAY_BIN" AGENTGATEWAY_BIN="$work/sans-gardes" bash "$contract"
  grep -q '^RAKAZO_GATEWAY_GUARD=FAIL agentgateway=' "$sortie" || { echo "FAIL le contrat n'est pas alle au bout" >&2; failed=1; }
  if awk '/^FAIL / && !/^FAIL [a-z0-9-]+ code=L[0-9]+$/ {trop = 1} END {exit !trop}' "$sortie"; then
    echo "FAIL la sortie montre plus que le cas et le code" >&2; failed=1
  fi
}

cas_meme_jeton() {
  # Meme jeton echange pour les deux personnes : l'echec attendu est celui de la lecture par personne, et lui seul
  # parmi les routes. Ligne comptee dans le second bloc Python, comme le code affiche.
  local debut lecture
  debut=$(grep -n "^python3 - <<'PY'" "$contract" | sed -n '2s/:.*//p')
  lecture=$(grep -nF 'errors.append(f"fichiers: {sub} {tool} {arguments}' "$contract" | cut -d: -f1)
  attendre "meme jeton pour deux personnes" 1 "^FAIL fichiers code=L$((lecture - debut))\$" \
    env CONTRAT_ROUGE=meme_jeton bash "$contract"
  if grep '^FAIL ' "$sortie" | grep -v '^FAIL fichiers code=L' >"$work/autres"; then
    echo "FAIL meme jeton : une autre route echoue aussi" >&2; failed=1
  fi
}

cas_cle_echangee() {
  # Cle echangee : bob porte la cle d'alice. Les routes a cle personnelle doivent echouer, toutes et elles seules.
  attendre "cle personnelle echangee" 1 '^FAIL recettes code=L[1-9][0-9]*$' env CONTRAT_ROUGE=cle_echangee bash "$contract"
  grep -Eq '^FAIL photos code=L[1-9][0-9]*$' "$sortie" || { echo "FAIL cle echangee : la route photos n'echoue pas" >&2; failed=1; }
  if awk '/^FAIL / && !/^FAIL (recettes|photos) code=L/ {autre = 1} END {exit !autre}' "$sortie"; then
    echo "FAIL cle echangee : une autre route echoue aussi" >&2; failed=1
  fi
}

cas_recettes() {
  # Recettes du foyer : la regle perd la liste signee dans le jeton. Seule la route de la famille doit echouer.
  attendre "recettes sans la liste du jeton" 1 '^FAIL famille-demandes code=L[1-9][0-9]*$' env CONTRAT_ROUGE=recettes_sans_garde bash "$contract"
  if awk '/^FAIL / && !/^FAIL famille-demandes code=L/ {autre = 1} END {exit !autre}' "$sortie"; then
    echo "FAIL recettes sans la liste du jeton : une autre route echoue aussi" >&2; failed=1
  fi
}

if [[ -n ${AGENTGATEWAY_BIN:-} ]]; then
  cas=(cas_garde_perdue cas_meme_jeton cas_cle_echangee cas_recettes)
  pids=()
  for c in "${cas[@]}"; do
    ( sortie=$work/sortie.$c; failed=0; "$c" >"$work/journal.$c" 2>&1; exit "$failed" ) &
    pids+=($!)
  done
  for i in "${!cas[@]}"; do
    rc=0; wait "${pids[$i]}" || rc=$?
    cat "$work/journal.${cas[$i]}"
    [[ $rc == 0 ]] || { echo "FAIL ${cas[$i]}" >&2; failed=1; }
  done
elif [[ ${AGENTGATEWAY_REQUIRED:-} == 1 ]]; then
  echo "FAIL garde perdue, meme jeton, cle echangee, recettes : AGENTGATEWAY_BIN absent" >&2; failed=1
else
  echo "NOT_TESTED garde perdue, meme jeton, cle echangee, recettes : AGENTGATEWAY_BIN absent"
fi
echo "MCP_GATEWAY_CONTRACT_ROUGE=$([[ $failed == 0 ]] && echo PASS || echo FAIL)"
exit "$failed"
