#!/usr/bin/env bash
# PLT-586 (lot B1 de PLT-394) : durcissement Argo CD.
#
# 1. argocd-cm : regle de sante Lua pour argoproj.io/Application et ignoreDifferences
#    pour les Rollouts (argoproj.io/Rollout). Les deux Argo CD du depot (homelab et
#    oracle-a1) ont le meme modele App of Apps -> meme contrat.
#    Le chart argo-cd rend `configs.cm` tel quel dans la ConfigMap argocd-cm : les
#    valeurs Helm sont donc la source verifiee ici (le rendu helm n'est pas rejoue
#    dans ce test, il est fait par la CI).
# 2. Tout AppProject et tout ApplicationSet de k8s/ porte
#    `argocd.argoproj.io/sync-options: Prune=false` : le root ne peut pas elaguer
#    l'objet Argo qui porte les Applications de toutes les apps.
#
# Le Lua est execute avec python `lupa` quand il est installe (SKIP sinon, jamais un PASS).
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "FAIL: yq is required" >&2; exit 2; }

homelab_cm="$root/k8s/infrastructure/controllers/argocd/values.yaml"
oke_cm="$root/k8s/clusters/oracle-a1/bootstrap/values.yaml"

# --- 1. argocd-cm : sante Lua Application + ignoreDifferences Rollouts -------------------
for v in "$homelab_cm" "$oke_cm"; do
  [[ -f $v ]] || fail "argocd-cm values missing: $v"
  lua=$(yq -r '.configs.cm["resource.customizations.health.argoproj.io_Application"]' "$v")
  [[ -n $lua && $lua != null ]] || fail "Application health Lua missing in $v"
  # Une Application auto-geree (le root se suit lui-meme) ne doit pas attendre sa
  # propre sante : sinon son sync se bloque jusqu'au delai du controleur (PLT-396).
  grep -q 'tracking-id' <<<"$lua" || fail "Application health Lua must short-circuit self-managed Applications in $v"
  grep -q 'obj.status.health.status == "Healthy"' <<<"$lua" || fail "Application health Lua must read the child health status in $v"
  grep -q 'obj.status.sync.status == "Synced"' <<<"$lua" || fail "Application health Lua must read the child sync status in $v"
  ign=$(yq -r '.configs.cm["resource.customizations.ignoreDifferences.argoproj.io_Rollout"]' "$v")
  [[ -n $ign && $ign != null ]] || fail "Rollout ignoreDifferences missing in $v"
  grep -q 'jqPathExpressions' <<<"$ign" || fail "Rollout ignoreDifferences must use jqPathExpressions in $v"
  grep -q 'creationTimestamp' <<<"$ign" || fail "Rollout ignoreDifferences must ignore the pod template creationTimestamp in $v"
done

# --- 2. Prune=false sur chaque AppProject et ApplicationSet de k8s/ --------------------
found=0
while IFS= read -r f; do
  [[ -f $f ]] || continue
  while IFS= read -r row; do
    [[ -n $row ]] || continue
    found=$((found + 1))
    kind=${row%% *}
    rest=${row#* }
    name=${rest%% *}
    opt=${rest#* }
    [[ $opt == "Prune=false" ]] || fail "$kind $name has no argocd.argoproj.io/sync-options: Prune=false ($f)"
  done < <(yq eval 'select(.kind == "AppProject" or .kind == "ApplicationSet") |
    .kind + " " + .metadata.name + " " + (.metadata.annotations."argocd.argoproj.io/sync-options" // "MISSING")' "$f" | grep -v '^---$')
done < <(grep -rlE '"?kind"?[[:space:]]*:[[:space:]]*"?(AppProject|ApplicationSet)"?' "$root/k8s" --include='*.yaml' | sort)
((found > 0)) || fail "no AppProject or ApplicationSet found under k8s/"

# --- 3. execution du Lua (lupa) ------------------------------------------------------
if python3 -I -c 'import lupa' 2>/dev/null; then
  for v in "$homelab_cm" "$oke_cm"; do
    LUA_SRC=$(yq -r '.configs.cm["resource.customizations.health.argoproj.io_Application"]' "$v") python3 -I - <<'PY'
import os, sys
from lupa import LuaRuntime
rt = LuaRuntime(unpack_returned_tuples=True)
# Argo CD health Lua runs without the string/os/io/math libraries: mirror it.
rt.execute("string = nil; os = nil; io = nil; math = nil")
fn = rt.eval("function(obj)\n" + os.environ["LUA_SRC"] + "\nend")
H = lambda h, s: {"status": {"health": {"status": h}, "sync": {"status": s}}}
def T(name, tid, h, s):
    o = H(h, s)
    o["metadata"] = {"name": name, "namespace": "argocd",
                     "annotations": {"argocd.argoproj.io/tracking-id": tid}}
    return o
cases = [({}, "Progressing"),
         (H("Healthy", "Synced"), "Healthy"),
         (H("Healthy", "OutOfSync"), "Progressing"),
         (H("Progressing", "Synced"), "Progressing"),
         (H("Degraded", "Synced"), "Degraded"),
         (H("Degraded", "OutOfSync"), "Degraded"),
         # une Application auto-geree (le root se suit lui-meme) est Healthy sans attendre
         (T("root", "root:argoproj.io/Application:argocd/root", "Healthy", "OutOfSync"), "Healthy"),
         (T("root", "root:argoproj.io/Application:argocd/root", "Progressing", "OutOfSync"), "Healthy"),
         # une Application enfant reste en attente tant qu'elle n'est pas Synced+Healthy
         (T("app-it-tools", "root:argoproj.io/Application:argocd/app-it-tools", "Healthy", "OutOfSync"), "Progressing")]
def conv(o):
    return rt.table_from({k: conv(v) if isinstance(v, dict) else v for k, v in o.items()})
for obj, want in cases:
    got = fn(conv(obj))["status"]
    if got != want:
        sys.exit(f"FAIL: Lua {obj} -> {got}, want {want}")
print("lua cases PASS")
PY
  done
else
  echo "SKIP: python lupa not installed, Lua not executed"
fi
echo "argo-health-prune-contract PASS"
