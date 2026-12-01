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
  local id=$1 role=$2 pod=$3 nonce=${4:-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')} state=${5:-completed}
  local created=${6:-2026-12-01T00:00:00Z} prompt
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
  jq -cn --arg id "$id" --arg p "$prompt" --arg pod "$pod" --arg s "$state" --arg c "$created" \
    '{id: $id, title: "Tâche \($id)", prompt: $p, state: $s, containerId: $pod, createdAt: $c,
      startedAt: ($c | sub("T00:00:00Z$"; "T00:05:00Z"))}'
}
# Toute liste commence par une tâche plus ancienne que les pods : l'historique est couvert.
OLDEST=$(task w0 repo-worker optio-repo-work1-0 '' completed 2026-11-30T22:00:00Z)
tasks() { printf '[%s]\n' "$(IFS=,; echo "$OLDEST,$*")" >"$tmp/tasks.json"; }
# Résumé de pod (forme produite par le filtre documenté) : noms et types, aucune valeur.
pod() { # pod <nom> <isolation> [création]
  jq -cn --arg n "$1" --arg i "$2" --arg c "${3:-2026-11-30T23:00:00Z}" '{name: $n, creationTimestamp: $c,
    labels: {"managed-by": "optio", "optio.isolation": $i, "optio.network-policy": "restricted"},
    serviceAccountName: "optio-agent", automountServiceAccountToken: false,
    containers: [{name: "main", kind: "container", env: [{name: "OPTIO_REPO_URL", from: null}], envFrom: []}],
    volumes: [{name: "home", type: "persistentVolumeClaim", claimName: "home-\($n)"}]}'
}
pods() { printf '{"items":[%s]}\n' "$(IFS=,; echo "$*")" >"$tmp/pods.json"; }
pvcs_for() { jq '{items: [.items[] | {name: "home-\(.name)", creationTimestamp: "2026-11-30T23:00:00Z"}]}' "$tmp/pods.json" >"$tmp/pvcs.json"; }
pod_set() { jq "$1" "$tmp/pods.json" >"$tmp/p" && mv "$tmp/p" "$tmp/pods.json"; }
tasks_set() { jq "$1" "$tmp/tasks.json" >"$tmp/t" && mv "$tmp/t" "$tmp/tasks.json"; }
# Règles jugées avec la politique cible (environnement de revue sans clé d'écriture, liste complète) :
# seule l'API du module le permet, la ligne de commande garde la politique d'Optio 0.26.4.
judge() { # judge <cas> <statut> <motif> [revue]
  # Premier argument factice : process.argv[1] ne doit pas désigner le module, sinon il se lancerait en CLI.
  node --input-type=module -e '
    import fs from "node:fs";
    const [, , modulePath, tasks, pods, pvcs, keys, now, review] = process.argv;
    const m = await import(modulePath);
    const read = (p) => JSON.parse(fs.readFileSync(p, "utf8"));
    if (!m.checkPodSummary(read(pods))) { console.log(JSON.stringify({ status: "INVALID" })); process.exit(0); }
    const r = m.prove({ reviewTaskId: review || "r1", tasks: read(tasks), pods: read(pods), pvcs: read(pvcs),
      keys: read(keys), repo: "smadjapaul/kube-ops", now: Number(now),
      policy: { ...m.OPTIO_0264_POLICY, runWriteCredential: false, taskListComplete: true } });
    console.log(JSON.stringify(r));
  ' judge "$proof" "$tmp/tasks.json" "$tmp/pods.json" "$tmp/pvcs.json" "$tmp/keys.json" "$NOW" "${4:-}" >"$tmp/out"
  jq -e --arg s "$2" '.status == $s' "$tmp/out" >/dev/null || fail "case=$1 want=$2 out=$(cat "$tmp/out")"
  grep -qF -- "$3" "$tmp/out" || fail "case=$1 missing=$3 out=$(cat "$tmp/out")"
  cases=$((cases + 1))
}
R=optio-repo-review1-0
W=optio-repo-work1-0
base() {
  tasks "$(task r1 pr-reviewer "$R")" "$(task r2 pr-reviewer "${R%-0}-1")" "$(task w1 repo-worker "$W")"
  pods "$(pod "$R" iso-review)" "$(pod "$W" iso-work)"; pvcs_for
}

# Ligne de commande : politique d'Optio 0.26.4, non réglable, toujours NOT_PROVEN.
base; rc=0
node "$proof" --review-task r1 --tasks "$tmp/tasks.json" --pods "$tmp/pods.json" --pvcs "$tmp/pvcs.json" \
  --keys "$tmp/keys.json" --repo "$REPO" --now "$NOW" >"$tmp/out" 2>/dev/null || rc=$?
if [ "$rc" -ne 1 ] || ! grep -qF 'run_write_credential' "$tmp/out" || ! grep -qF 'task_list_unverifiable' "$tmp/out"; then
  fail "case=cli-optio-0.26.4 rc=$rc out=$(cat "$tmp/out")"
fi
rc=0; node "$proof" --review-task r1 --tasks "$tmp/tasks.json" --pods "$tmp/pods.json" --pvcs "$tmp/pvcs.json" \
  --keys "$tmp/keys.json" --repo "$REPO" --now "$NOW" --policy "$tmp/keys.json" >"$tmp/out" 2>/dev/null || rc=$?
[ "$rc" -eq 2 ] || fail "case=cli-policy-refused rc=$rc"
# Point d'entrée par un lien symbolique et par un chemin avec espace : il s'exécute, jamais en silence.
mkdir -p "$tmp/a b"; cp "$proof" "$envelope" "$tmp/a b/"; ln -s "$repo_root/scripts/optio" "$tmp/link"
for entry in "$tmp/a b/review-isolation-proof.mjs" "$tmp/link/review-isolation-proof.mjs"; do
  rc=0; node "$entry" >"$tmp/out" 2>/dev/null || rc=$?
  if [ "$rc" -ne 2 ] || ! grep -qF 'invalid_input' "$tmp/out"; then fail "case=entry-point path=$entry rc=$rc"; fi
done
cases=$((cases + 4))

# Politique cible : PROVEN seulement pour un pod réservé aux revues signées.
base; judge proven PROVEN '"status":"PROVEN"'
tasks "$(task r1 pr-reviewer "$R")" "$(task w1 repo-worker "$R")"; judge worker-same-pod NOT_PROVEN shared_with_non_review
tasks "$(task r1 pr-reviewer "$R")" "$(task w1 repair "${R%-0}-1")"; judge repair-same-set NOT_PROVEN shared_with_non_review
tasks "$(task r1 pr-reviewer "$R")" "$(task u1 none "$R")"; judge unsigned-same-pod NOT_PROVEN shared_with_non_review
tasks "$(task r1 pr-reviewer "$R" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)" "$(task r2 pr-reviewer "$R" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)"
judge nonce-reused NOT_PROVEN nonce_reused
tasks "$(task r1 repo-worker "$R")"; judge review-wrong-role NOT_PROVEN review_envelope
tasks "$(task r1 pr-reviewer "$R" '' failed)"; judge review-failed NOT_PROVEN review_not_completed
base; tasks_set '(.[] | select(.id == "r1")).settings = {controllerAccess: "manage"}'; judge controller-access NOT_PROVEN controller_access
base; pods "$(pod "$R" iso-review 2026-11-29T00:00:00Z)" "$(pod "$W" iso-work)"; judge pod-older NOT_PROVEN history_not_covered
base; echo '{"items":[]}' >"$tmp/pvcs.json"; judge pvc-missing NOT_PROVEN pvc_unknown
base; pod_set '(.items[0].containers[0].env) += [{name: "OPTIO_CREDENTIAL_SECRET", from: null}]'; judge shared-secret NOT_PROVEN shared_write_secret
base; pod_set '.items[0].automountServiceAccountToken = true'; judge sa-token NOT_PROVEN sa_token
base; pod_set '.items[0].labels["optio.network-policy"] = "unrestricted"'; judge network NOT_PROVEN network_policy
base; pods "$(pod "$R" iso-review)" "$(pod "$W" iso-review)"; pvcs_for; judge isolation-shared NOT_PROVEN isolation_shared
base; pod_set '.items[0].shareProcessNamespace = true'; judge share-pid NOT_PROVEN host_or_pid_shared
# Relecture de #2246 : sept faux PROVEN fermés.
base; pod_set '.items[0].containers[0].envFrom = [{secret: "x"}]'; judge env-from NOT_PROVEN env_from
base; pod_set '.items[0].volumes += [{name: "s", type: "secret"}]'; judge secret-volume NOT_PROVEN volume_type
base; pod_set '.items[0].volumes += [{name: "t", type: "projected"}]'; judge projected-volume NOT_PROVEN volume_type
base; pod_set '.items[0].containers += [{name: "debug", kind: "ephemeral", env: [], envFrom: []}]'; judge ephemeral NOT_PROVEN ephemeral_container
base; tasks_set '(.[] | select(.id == "w1")).containerId = null'; judge container-id-erased NOT_PROVEN task_without_pod
base; pods "$(pod "$R" iso-review 2026-12-01T01:00:00Z)" "$(pod "$W" iso-work)"; pvcs_for; judge pod-recreated NOT_PROVEN pod_recreated
# Pod neuf, créé après la tâche mais avant son démarrage : c'est bien le sien.
base; pods "$(pod "$R" iso-review 2026-12-01T00:02:00Z)" "$(pod "$W" iso-work)"; pvcs_for
jq '.items |= map(.creationTimestamp = "2026-11-30T23:00:00Z")' "$tmp/pvcs.json" >"$tmp/v" && mv "$tmp/v" "$tmp/pvcs.json"
judge fresh-pod PROVEN '"status":"PROVEN"'
base; tasks_set '(.[] | select(.id == "r1")) |= del(.startedAt)'; judge no-started-at NOT_PROVEN pod_recreated
# Relecture 3 : dates analysées, pas comparées comme chaînes (fuseau, fraction de seconde).
base; tasks_set '(.[] | select(.id == "r1")).startedAt = "2026-12-01T01:05:00+01:00"'; judge offset-date PROVEN '"status":"PROVEN"'
base; tasks_set '(.[] | select(.id == "r1")).startedAt = "2026-11-30T22:30:00.000-01:00"'; judge offset-after PROVEN '"status":"PROVEN"'
base; tasks_set '(.[] | select(.id == "r1")).startedAt = "pas une date"'; judge bad-date NOT_PROVEN pod_recreated
base; tasks_set '(.[] | select(.id == "w1")).createdAt = "hier"'; judge bad-created NOT_PROVEN history_not_covered
base; pod_set '(.items[0].containers[0].env) += [{name: "X", from: "secretKeyRef"}]'; judge env-secret NOT_PROVEN env_secret
# Résumé : toute valeur ou champ hors liste est refusé.
base; pod_set '(.items[0].containers[0].env[0]) += {value: "x"}'; judge env-value INVALID '"INVALID"'
base; pod_set '.items[0].spec = {}'; judge raw-spec INVALID '"INVALID"'
base; pods "$(pod "$W" iso-work)"; pvcs_for; judge pod-gone NOT_PROVEN pod_unknown
base; judge unknown-task NOT_PROVEN review_task_unknown nope

echo "OPTIO_REVIEW_ISOLATION=PASS cases=$cases"
