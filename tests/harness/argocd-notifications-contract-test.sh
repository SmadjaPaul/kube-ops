#!/usr/bin/env bash
# PLT-396: Argo CD Notifications -> ntfy, Application health Lua, infra retry.
# Static contract on values.yaml / ExternalSecret / ApplicationSet; the Lua is
# executed with python `lupa` when installed (SKIP otherwise, never a pass).
set -euo pipefail
# grep -q lit une substitution et non un tube : il s'arrête au premier motif, et `pipefail` ferait échouer yq.
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
v="$root/k8s/infrastructure/controllers/argocd/values.yaml"
fail() { echo "FAIL: $*" >&2; exit 1; }

[[ $(yq -r '.notifications.enabled' "$v") == true ]] || fail "notifications disabled"
[[ $(yq -r '.notifications.secret.create' "$v") == false ]] || fail "chart must not create the notifications secret"
grep -q '^url: \$ntfy-url$' < <(yq -r '.notifications.notifiers["service.webhook.ntfy"]' "$v") || fail "ntfy URL must come from the secret key ntfy-url"
for t in on-sync-failed on-health-degraded; do
  grep -q "project != 'previews'" < <(yq -r ".notifications.triggers[\"trigger.$t\"]" "$v") || fail "$t does not exclude previews"
  grep -q 'oncePer:' < <(yq -r ".notifications.triggers[\"trigger.$t\"]" "$v") || fail "$t has no oncePer"
  grep -qx "$t" < <(yq -r '.notifications.subscriptions[0].triggers[]' "$v") || fail "$t not subscribed"
done
# Per revision, an app that stays Degraded would alert again at each merge to main.
grep -qE 'oncePer: app\.status\.health\.lastTransitionTime$' < <(yq -r '.notifications.triggers["trigger.on-health-degraded"]' "$v") || fail "on-health-degraded must alert once per transition"
# A recipient is <service name>[:<target>]; the name is the last part of the notifier key. "webhook:ntfy" was
# refused by the controller on every alert ("notification service 'webhook' is not supported").
recipients=$(yq -r '.notifications.subscriptions[].recipients[]' "$v")
[[ -n $recipients ]] || fail "no notification recipient"
while read -r r; do
  grep -qE "^service\.([^.]+\.)?${r%%:*}$" < <(yq -r '.notifications.notifiers | keys | .[]' "$v") || fail "recipient $r: no notifier named ${r%%:*}"
done <<<"$recipients"
es="$root/k8s/infrastructure/controllers/argocd/externalsecret-notifications.yaml"
[[ $(yq -r '.spec.target.name' "$es") == argocd-notifications-secret ]] || fail "ExternalSecret target name"
[[ $(yq -r '.spec.data[0].remoteRef.key' "$es") == ALERTMANAGER_NTFY_URL ]] || fail "ExternalSecret must reuse the existing Doppler key"
grep -q externalsecret-notifications.yaml "$root/k8s/infrastructure/controllers/argocd/kustomization.yaml" || fail "ExternalSecret not in kustomization"
limit=$(yq -r 'select(.kind=="ApplicationSet").spec.template.spec.syncPolicy.retry.limit' "$root/k8s/bootstrap/argocd-root/infrastructure-applicationset.yaml" | awk '$0 != "---" && !seen++')
(( limit >= 3 && limit <= 5 )) || fail "infrastructure retry limit $limit not in 3..5"

lua=$(yq -r '.configs.cm["resource.customizations.health.argoproj.io_Application"]' "$v")
[[ -n $lua && $lua != null ]] || fail "Application health Lua missing"
# A self-managed Application (root tracks itself) must not wait for its own
# health: it deadlocked the root sync on 21/11 (PLT-396).
grep -q 'tracking-id' <<<"$lua" || fail "Application health Lua must short-circuit self-managed Applications (tracking-id)"
for k in velero.io_Backup policies.kyverno.io_ValidatingPolicy; do
  [[ $(yq -r ".configs.cm[\"resource.customizations.health.$k\"]" "$v") != null ]] || fail "health Lua missing for $k (PLT-417)"
done
grep -q PartiallyFailed < <(yq -r '.configs.cm["resource.customizations.health.velero.io_Backup"]' "$v") || fail "Backup health Lua must handle PartiallyFailed"
grep -q WebhookConfigured < <(yq -r '.configs.cm["resource.customizations.health.policies.kyverno.io_ValidatingPolicy"]' "$v") || fail "ValidatingPolicy health Lua must key on WebhookConfigured"
if python3 -I -c 'import lupa' 2>/dev/null; then
  LUA_SRC=$lua python3 -I - <<'PY'
import os, sys
from lupa import LuaRuntime
rt = LuaRuntime(unpack_returned_tuples=True)
# Argo CD health Lua runs without the string/os/io/math libraries: mirror it.
rt.execute("string = nil; os = nil; io = nil; math = nil")
fn = rt.eval("function(obj)\n" + os.environ["LUA_SRC"] + "\nend")
def run(obj): 
    r = fn(rt.table_from(obj)); return r["status"]
H = lambda h, s: {"status": {"health": {"status": h}, "sync": {"status": s}}}
cases = [({}, "Progressing"), (H("Healthy", "Synced"), "Healthy"), (H("Healthy", "OutOfSync"), "Progressing"),
         (H("Progressing", "Synced"), "Progressing"), (H("Degraded", "Synced"), "Degraded"), (H("Degraded", "OutOfSync"), "Degraded")]
def T(name, tid, h, s):
    o = H(h, s); o["metadata"] = {"name": name, "namespace": "argocd", "annotations": {"argocd.argoproj.io/tracking-id": tid}}; return o
cases += [(T("root", "root:argoproj.io/Application:argocd/root", "Healthy", "OutOfSync"), "Healthy"),
          (T("root", "root:argoproj.io/Application:argocd/root", "Progressing", "OutOfSync"), "Healthy"),
          (T("apps-ai", "root:argoproj.io/Application:argocd/apps-ai", "Healthy", "OutOfSync"), "Progressing")]
def conv(o):
    return rt.table_from({k: conv(v) if isinstance(v, dict) else v for k, v in o.items()})
for obj, want in cases:
    got = fn(conv(obj))["status"]
    if got != want: sys.exit(f"FAIL: Lua {obj} -> {got}, want {want}")
print("lua cases PASS")
PY
else
  echo "SKIP: python lupa not installed, Lua not executed"
fi
echo "argocd-notifications-contract PASS"
