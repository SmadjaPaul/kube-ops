#!/usr/bin/env bash
# PLT-628: le rendu kustomize du test ha-agent-mcp-smoke ne doit pas mourir de SIGPIPE.
#
# Cause du test instable (reproduction: 27 echecs sur 40 executions en parallele
# sous charge, 0 sur 20 executions seules) : `kustomize build "$APP" | grep -q ...`
# branche un producteur (~97 Ko de YAML) sur un consommateur qui sort a la premiere
# correspondance. grep -q ferme alors le tube, la derniere ecriture de kustomize
# prend EPIPE, kustomize meurt de SIGPIPE et sort en 141 ; avec `set -o pipefail`
# le pipeline vaut 141 et le test echoue. La course entre la sortie de grep et la
# derniere ecriture de kustomize depend de la charge : d'ou un echec par
# intermittence, jamais en execution seule.
#
# Ce test rejoue la scene de facon deterministe : un faux `kustomize` ecrit la
# correspondance attendue, laisse grep sortir, puis ecrit plus que le tampon du
# tube (64 Ko). Le script sous test doit finir en 0 : il doit capturer le rendu
# puis chercher dedans, jamais brancher le producteur sur `grep -q`.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/tests/harness/ha-agent-mcp-smoke-test.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Faux kustomize : la correspondance attendue, une pause pour que grep ait le
# temps de sortir, puis 200 Ko (le tampon du tube fait 64 Ko).
cat >"$work/kustomize" <<'FAKE'
#!/usr/bin/env bash
echo 'name: ha-agent-mcp-smoke-script'
sleep 0.2
for i in $(seq 1 200); do printf '%01024d\n' "$i"; done
FAKE
chmod +x "$work/kustomize"

rc=0
PATH="$work:$PATH" bash "$SCRIPT" >"$work/out" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "FAIL: le rendu du test ha-agent-mcp-smoke doit survivre a un consommateur qui sort tot (rc=$rc)" >&2
  cat "$work/out" >&2
  exit 1
fi
grep -q 'ha-agent-mcp-smoke-test: PASS' "$work/out" || {
  echo "FAIL: le test ha-agent-mcp-smoke n'a pas rendu son verdict" >&2
  cat "$work/out" >&2
  exit 1
}
echo "ha-agent-mcp-smoke-render-test: PASS"
