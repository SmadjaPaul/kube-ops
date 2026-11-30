#!/usr/bin/env bash
# PLT-676 : tests hors réseau de scripts/optio/review-isolation-proof.mjs (preuve RUNTIME
# d'isolation d'une revue Optio). Clé Ed25519 jetable, aucune valeur de secret.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
proof="$repo_root/scripts/optio/review-isolation-proof.mjs"
envelope="$repo_root/scripts/optio/role-envelope.mjs"
if ! command -v jq >/dev/null || ! command -v node >/dev/null; then
  echo "OPTIO_REVIEW_ISOLATION=BLOCKED reason=jq_or_node_required"; exit 2
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_REVIEW_ISOLATION=FAIL $*" >&2; exit 1; }
cases=0
for list in check-bash-tests.list check-bash-tests-ci.list; do
  grep -qx 'tests/harness/optio-review-isolation-test.sh' "$repo_root/scripts/$list" || fail "reason=not_listed list=$list"
done

NOW=1796083200
REPO=smadjapaul/kube-ops
H=1111111111111111111111111111111111111111
B=2222222222222222222222222222222222222222
node -e '
const c = require("crypto"), f = require("fs");
const { publicKey, privateKey } = c.generateKeyPairSync("ed25519");
f.writeFileSync(process.argv[1], privateKey.export({ type: "pkcs8", format: "pem" }));
f.writeFileSync(process.argv[2], JSON.stringify([{ id: "test-1", spki: publicKey.export({ type: "spki", format: "der" }).toString("base64") }]));
' "$tmp/key.pem" "$tmp/keys.json"

# task <id> <rôle|none> <conteneur> [nonce] [état] : une tâche Optio, prompt signé par le dispatcher.
task() {
  local id=$1 role=$2 pod=$3 nonce=${4:-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')} state=${5:-completed} prompt
  printf 'Texte du ticket, non fiable.' >"$tmp/rest.txt"
  if [ "$role" = none ]; then
    prompt="[REVUE PR-7 $H] sans enveloppe"
  else
    jq -n --arg role "$role" --arg repo "$REPO" --arg h "$H" --arg b "$B" --arg n "$nonce" --argjson now "$NOW" '
      {v: 1, kid: "test-1", role: $role, repo: $repo, ticket: "PLT-676"}
      + (if $role == "pr-reviewer" then {pr: 7, head: $h, base: $b} else {} end)
      + {model: "text/strong", iat: ($now - 60), exp: ($now + 3600), nonce: $n}' >"$tmp/payload.json"
    prompt="$(node "$envelope" sign --payload "$tmp/payload.json" --prompt-rest "$tmp/rest.txt" --key "$tmp/key.pem")
$(cat "$tmp/rest.txt")"
  fi
  jq -cn --arg id "$id" --arg p "$prompt" --arg pod "$pod" --arg s "$state" \
    '{id: $id, title: "Tâche \($id)", prompt: $p, state: $s, containerId: $pod, createdAt: "2026-12-01T00:00:00Z"}'
}
tasks() { printf '[%s]\n' "$(IFS=,; echo "$*")" >"$tmp/tasks.json"; }
pod() { # pod <nom> <isolation> [création]
  jq -cn --arg n "$1" --arg i "$2" --arg c "${3:-2026-12-01T00:00:00Z}" '{metadata: {name: $n, creationTimestamp: $c,
    labels: {"managed-by": "optio", "optio.type": "repo-pod", "optio.isolation": $i, "optio.network-policy": "restricted"}},
    spec: {serviceAccountName: "optio-agent", automountServiceAccountToken: false,
      containers: [{name: "main", env: [{name: "OPTIO_REPO_URL"}, {name: "HOME"}]}],
      volumes: [{name: "home", persistentVolumeClaim: {claimName: "home-\($n)"}}]}}'
}
pods() { printf '{"items":[%s]}\n' "$(IFS=,; echo "$*")" >"$tmp/pods.json"; }
pvcs_for() { jq '{items: [.items[] | {metadata: {name: "home-\(.metadata.name)", creationTimestamp: "2026-12-01T00:00:00Z"}}]}' \
  "$tmp/pods.json" >"$tmp/pvcs.json"; }
pod_set() { jq "$1" "$tmp/pods.json" >"$tmp/p" && mv "$tmp/p" "$tmp/pods.json"; }
run() { # run <cas> <rc> <motif> [revue]
  local rc=0
  node "$proof" --review-task "${4:-r1}" --tasks "$tmp/tasks.json" --pods "$tmp/pods.json" --pvcs "$tmp/pvcs.json" \
    --keys "$tmp/keys.json" --repo "$REPO" --now "$NOW" --policy "${POLICY:-$tmp/policy.json}" >"$tmp/out" 2>/dev/null || rc=$?
  [ "$rc" -eq "$2" ] || fail "case=$1 rc=$rc want=$2 out=$(cat "$tmp/out")"
  grep -qF -- "$3" "$tmp/out" || fail "case=$1 missing=$3 out=$(cat "$tmp/out")"
  cases=$((cases + 1))
}
# Politique de test : un environnement de revue sans clé de jeton d'écriture (cible), sauf cas « optio-0.26.4 ».
jq -n '{serviceAccount: "optio-agent", networkPolicy: "restricted", runWriteCredential: false,
  forbiddenEnv: ["OPTIO_CREDENTIAL_SECRET", "OPTIO_GIT_CREDENTIAL_URL", "OPTIO_GIT_TASK_CREDENTIAL_URL", "GITHUB_TOKEN", "GH_TOKEN"]}' \
  >"$tmp/policy.json"
R=optio-repo-review1-0
W=optio-repo-work1-0
base() {
  tasks "$(task r1 pr-reviewer "$R")" "$(task r2 pr-reviewer "${R%-0}-1")" "$(task w1 repo-worker "$W")"
  pods "$(pod "$R" iso-review)" "$(pod "$W" iso-work)"; pvcs_for
}

# Pod réservé aux revues signées, clés d'isolation distinctes, historique couvert : PROVEN.
base; run proven 0 '"status":"PROVEN"'
# Optio 0.26.4 tel quel (politique par défaut) : toujours NOT_PROVEN, la revue peut obtenir un jeton d'écriture.
base; rc=0
node "$proof" --review-task r1 --tasks "$tmp/tasks.json" --pods "$tmp/pods.json" --pvcs "$tmp/pvcs.json" \
  --keys "$tmp/keys.json" --repo "$REPO" --now "$NOW" >"$tmp/out" 2>/dev/null || rc=$?
if [ "$rc" -ne 1 ] || ! grep -qF 'run_write_credential' "$tmp/out"; then fail "case=optio-0.26.4 rc=$rc out=$(cat "$tmp/out")"; fi
cases=$((cases + 1))
# Une tâche d'écriture (ou une « revue » non signée) a tourné sur le même pod : NOT_PROVEN.
tasks "$(task r1 pr-reviewer "$R")" "$(task w1 repo-worker "$R")"; run worker-same-pod 1 'shared_with_non_review'
tasks "$(task r1 pr-reviewer "$R")" "$(task w1 repair "${R%-0}-1")"; run repair-same-set 1 'shared_with_non_review'
tasks "$(task r1 pr-reviewer "$R")" "$(task u1 none "$R")"; run unsigned-same-pod 1 'shared_with_non_review'
# Registre des nonces : une enveloppe rejouée sur une autre tâche.
tasks "$(task r1 pr-reviewer "$R" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)" "$(task r2 pr-reviewer "$R" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)"
run nonce-reused 1 'nonce_reused'
# Revue elle-même : rôle, état, accès contrôleur.
tasks "$(task r1 repo-worker "$R")"; run review-wrong-role 1 'review_envelope'
tasks "$(task r1 pr-reviewer "$R" '' failed)"; run review-failed 1 'review_not_completed'
base; jq '(.[] | select(.id == "r1")).settings = {controllerAccess: "manage"}' "$tmp/tasks.json" >"$tmp/t" && mv "$tmp/t" "$tmp/tasks.json"
run controller-access 1 'controller_access'
# Historique : pod ou volume plus ancien que la plus vieille tâche listée.
base; pods "$(pod "$R" iso-review 2026-11-29T00:00:00Z)" "$(pod "$W" iso-work)"; run pod-older 1 'history_not_covered'
base; echo '{"items":[]}' >"$tmp/pvcs.json"; run pvc-missing 1 'pvc_unknown'
# Spécification : secret d'écriture partagé (cas d'Optio 0.26.4), jeton k8s, réseau, clé partagée.
base; pod_set '(.items[0].spec.containers[0].env) += [{name: "OPTIO_CREDENTIAL_SECRET"}]'; run shared-secret 1 'shared_write_secret'
base; pod_set '.items[0].spec.automountServiceAccountToken = true'; run sa-token 1 'sa_token'
base; pod_set '.items[0].metadata.labels["optio.network-policy"] = "unrestricted"'; run network 1 'network_policy'
base; pods "$(pod "$R" iso-review)" "$(pod "$W" iso-review)"; pvcs_for; run isolation-shared 1 'isolation_shared'
base; pod_set '.items[0].spec.shareProcessNamespace = true'; run share-pid 1 'share_pid'
# Entrées : pod disparu, tâche inconnue, valeurs de secret présentes.
base; pods "$(pod "$W" iso-work)"; pvcs_for; run pod-gone 1 'pod_unknown'
base; run unknown-task 1 'review_task_unknown' nope
base; pod_set '(.items[0].spec.containers[0].env[0]) += {value: "x"}'; run env-values 2 'invalid_input'

echo "OPTIO_REVIEW_ISOLATION=PASS cases=$cases"
