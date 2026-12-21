#!/usr/bin/env bash
# PLT-676 (option B, lot 2b) : CronJob du runner et décisions du runner (scripts/optio/review-runner.mjs),
# hors réseau.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
runner="$repo_root/scripts/optio/review-runner.mjs"
render="$repo_root/scripts/optio/review-job-render.sh"
bundle="$repo_root/scripts/optio/review-bundle-render.sh"
release="$repo_root/scripts/optio/pi-release.json"
for tool in jq yq node kustomize; do
  command -v "$tool" >/dev/null || { echo "OPTIO_REVIEW_RUNNER=BLOCKED reason=${tool}_required"; exit 2; }
done
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_REVIEW_RUNNER=FAIL $*" >&2; exit 1; }
cases=0
for list in check-bash-tests.list check-bash-tests-ci.list; do
  grep -qx 'tests/harness/optio-review-runner-test.sh' "$repo_root/scripts/$list" || fail "reason=not_listed list=$list"
done
# decide <cas> <mode> <rc attendu> <filtre jq attendu sur la sortie> : entrée dans $tmp/in.json
decide() {
  local rc=0
  node "$runner" "$2" --input "$tmp/in.json" >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq "$3" ] || fail "case=$1 rc=$rc want=$3 out=$(cat "$tmp/out") err=$(cat "$tmp/err")"
  jq -e "$4" "$tmp/out" >/dev/null || fail "case=$1 check=$4 out=$(cat "$tmp/out")"
  cases=$((cases + 1))
}

# CronJob : suspendu, jeton projeté explicite et court, deux Secrets en lecture seule (conteneur runner seul), image Pi de la release, ndots:1.
kustomize build "$repo_root/k8s/optional/factory-review" | yq -o=json eval-all '[.]' - |
  jq '[.[] | select(.kind == "CronJob" and .metadata.name == "review-runner")]' >"$tmp/cj.json"
pod='.[0].spec.jobTemplate.spec.template.spec'
image=$(jq -r '.pi.image' "$release")
for check in '.[0].spec.suspend == true' '.[0].metadata.namespace == "factory-review-control"' \
  "$pod.serviceAccountName == \"review-runner\" and $pod.automountServiceAccountToken == false" \
  "[$pod.volumes[] | select(.projected) | .projected.sources[] | select(.serviceAccountToken) | .serviceAccountToken.expirationSeconds] == [3600]" \
  "[$pod.volumes[] | keys[] | select(. != \"name\")] | all(IN(\"projected\", \"emptyDir\", \"secret\"))" \
  "[$pod.volumes[] | select(.secret) | .secret.secretName] | sort == [\"factory-review-github-app\", \"factory-review-role-key\"]" \
  "[$pod.volumes[] | select(.secret) | .secret.defaultMode] == [288, 288]" \
  "[$pod.containers[0].volumeMounts[] | select(.mountPath | startswith(\"/var/run/secrets/factory-review/\")) | [.mountPath, .readOnly]] | sort == [[\"/var/run/secrets/factory-review/github-app\", true], [\"/var/run/secrets/factory-review/kubernetes\", true], [\"/var/run/secrets/factory-review/role-key\", true]]" \
  "[$pod.initContainers[0].volumeMounts[].mountPath] | all(startswith(\"/var/run/secrets\") | not)" \
  "[$pod.initContainers[0].env[] | select(.name == \"RUNNER_COMMIT\") | .value] == [\"113fe7052fbaabfc4ef4ed3f590663a5abad7c2f\"]" \
  "[$pod.volumes[] | select(.projected) | .projected.sources[] | keys[0]] | all(IN(\"serviceAccountToken\", \"configMap\"))" \
  "[$pod.containers[], $pod.initContainers[] | .image] | all(. == \"$image\")" \
  "$pod.dnsConfig.options == [{\"name\": \"ndots\", \"value\": \"1\"}]" \
  "[$pod.containers[], $pod.initContainers[] | .env[]? | select(.valueFrom)] | length == 0" \
  "[$pod.containers[], $pod.initContainers[] | .envFrom // []] | flatten | length == 0" \
  "$pod.containers[0].command[-1] == \"run\"" \
  "[$pod.initContainers[0].env[] | select(.name == \"RUNNER_COMMIT\") | .value | test(\"^[0-9a-f]{40}$\")] == [true]" \
  "$pod.initContainers[0].command | join(\" \") | (contains(\"--branch\") or contains(\"main\")) | not" \
  "[$pod.containers[], $pod.initContainers[] | .resources.limits.cpu] | all(test(\"^[0-9]+$\"))" \
  "[$pod.containers[], $pod.initContainers[] | .securityContext | .readOnlyRootFilesystem == true and .allowPrivilegeEscalation == false] | all"; do
  jq -e "$check" "$tmp/cj.json" >/dev/null || fail "case=cronjob check=$check"
  cases=$((cases + 1))
done
# `run` sans Secret monté : échec fermé, code 3, raison nommée (aucune valeur).
rc=0; FACTORY_REVIEW_SECRET_ROOT="$tmp/no-secrets" node "$runner" run >"$tmp/out" 2>"$tmp/err" || rc=$?
[ "$rc" -eq 3 ] || fail "case=run-no-secret rc=$rc"
grep -q 'MISSING_SECRET' "$tmp/err" || fail "case=run-no-secret-reason"; cases=$((cases + 1))
# `run` enchaîné avec des entrées-sorties factices : publication seulement après preuve, refus sinon.
cycle=$(node "$repo_root/tests/harness/review-runner-cycle.mjs" "$repo_root") || fail "case=cycle $cycle"
case "$cycle" in REVIEW_RUNNER_CYCLE=PASS*) cases=$((cases + 26)) ;; *) fail "case=cycle out=$cycle" ;; esac

# 1. plan.
H=1111111111111111111111111111111111111111
B=2222222222222222222222222222222222222222
# Merge-base de la PR, signée comme base de l'enveloppe.
M=4444444444444444444444444444444444444444
cand() { # cand <numéro> [champ=valeur JSON]...
  local c
  c=$(jq -cn --argjson n "$1" --arg h "$H" --arg b "$B" '{repo: "SmadjaPaul/kube-ops", number: $n, head_sha: $h,
    merge_base: $b, author: "homelab-optio-factory[bot]", head_ref: "optio/task-1", head_repo: "SmadjaPaul/kube-ops",
    state: "open", base_ref: "main", draft: false, checks_green: true}')
  shift
  for kv in "$@"; do c=$(jq -c --argjson x "{${kv}}" '. + $x' <<<"$c"); done
  printf '%s' "$c"
}
plan_in() { # plan_in <candidats JSON> [jobs JSON] [revues publiées JSON]
  # Mêmes champs que scripts/optio/pi-merge-policy.json (workers, branch_prefix, base).
  jq -n --argjson c "$1" --argjson j "${2:-{\"items\":[]\}}" --argjson pub "${3:-[]}" --slurpfile r "$release" \
    '{candidates: $c, jobs: $j, published: $pub, release: $r[0], max: 2,
      policy: {workers: ["homelab-optio-factory[bot]"], branch_prefix: "optio/", base: "main"}}' >"$tmp/in.json"
}
plan_in "[$(cand 1)]"; decide plan-ok plan 0 '.reviews == [{"repo": "smadjapaul/kube-ops", "number": 1, "head": "1111111111111111111111111111111111111111", "merge_base": "2222222222222222222222222222222222222222"}]'
plan_in "[$(cand 1 '"draft":true'),$(cand 2 '"checks_green":false'),$(cand 3 '"author":"x"'),$(cand 4 '"head_ref":"claude/x"'),$(cand 5 '"head_repo":"evil/kube-ops"'),$(cand 6 '"repo":"SmadjaPaul/website"'),$(cand 7 '"repo":"Other/kube-ops"'),$(cand 8 '"head_sha":"abc"'),$(cand 9 '"state":"closed"'),$(cand 10 '"base_ref":"evil"')]"
decide plan-refusals plan 1 '[.skipped[].reason] == ["draft", "checks_not_green", "not_factory_author", "not_factory_branch", "fork", "pr_only", "unknown_repo", "invalid_sha", "not_open", "wrong_base"]'
plan_in "[$(cand 1)]" "{\"items\":[{\"metadata\":{\"labels\":{\"factory.review/pr\":\"1\",\"factory.review/head\":\"$H\"}}}]}"
decide plan-already-started plan 1 '.skipped[0].reason == "already_started"'
# Après la suppression du Job (24 h), une revue déjà publiée sur cette tête empêche le rejeu.
plan_in "[$(cand 1)]" '{"items":[]}' "[\"smadjapaul/kube-ops#1@$H\"]"
decide plan-already-reviewed plan 1 '.skipped[0].reason == "already_reviewed"'
plan_in "[$(cand 1),$(cand 2),$(cand 3)]"; decide plan-limit plan 0 '(.reviews | length) == 2 and .skipped[0].reason == "pass_limit"'
jq 'del(.published)' "$tmp/in.json" >"$tmp/x.json" && mv "$tmp/x.json" "$tmp/in.json"
rc=0; node "$runner" plan --input "$tmp/in.json" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "case=plan-missing-published rc=$rc"; cases=$((cases + 1))

# 2. bundle : enveloppe signée par une clé jetable, paquet relu après création.
NOW=1796083200
N=0123456789abcdef0123456789abcdef
node -e '
const c = require("crypto"), f = require("fs");
const { publicKey, privateKey } = c.generateKeyPairSync("ed25519");
f.writeFileSync(process.argv[1], privateKey.export({ type: "pkcs8", format: "pem" }));
f.writeFileSync(process.argv[2], JSON.stringify([{ id: "review-runner-1", spki: publicKey.export({ type: "spki", format: "der" }).toString("base64") }]));
' "$tmp/key.pem" "$tmp/keys.json"
# L'enveloppe signe base = merge-base (contrat du lot 3) : une seule valeur, transmise au Job.
jq -n --arg h "$H" --arg b "$M" --arg n "$N" --argjson now "$NOW" '{v: 1, kid: "review-runner-1", role: "pr-reviewer",
  repo: "smadjapaul/kube-ops", pr: 1, head: $h, base: $b, model: "text/strong", iat: ($now - 60), exp: ($now + 3600),
  nonce: $n}' >"$tmp/payload.json"
printf 'Consigne de revue.\n' >"$tmp/rest.txt"
envelope=$(node "$repo_root/scripts/optio/role-envelope.mjs" sign --payload "$tmp/payload.json" --prompt-rest "$tmp/rest.txt" --key "$tmp/key.pem")
mkdir -p "$tmp/b"; printf 'diff --git a/x b/x\n' >"$tmp/b/pr.diff"
{ printf '%s\n' "$envelope"; cat "$tmp/rest.txt"; } >"$tmp/b/task.md"
bash "$bundle" --dir "$tmp/b" >"$tmp/cm.json"
bsha=$(jq -r '.metadata.annotations["factory.review/bundle-sha256"]' "$tmp/cm.json")
bundle_in() { jq --arg s "$bsha" "{configMap: ($1), expectedSha: \$s}" "$tmp/cm.json" >"$tmp/in.json"; }
bundle_in '.'; decide bundle-ok bundle 0 '.valid == true'
bundle_in '.immutable = false'; decide bundle-mutable bundle 1 '.reasons | index("bundle_mutable")'
bundle_in '.data["pr.diff"] = "autre"'; decide bundle-content bundle 1 '.reasons | index("bundle_digest")'
bundle_in '.data["AGENTS.md"] = "x"'; decide bundle-extra-key bundle 1 '.reasons | index("bundle_keys")'
bundle_in '.metadata.name = "review-bundle-0000000000000000"'; decide bundle-name bundle 1 '.reasons | index("bundle_name")'
bundle_in '.binaryData = {"x": "AA=="}'; decide bundle-binary bundle 1 '.reasons | index("bundle_binary_data")'
bundle_in '.metadata.namespace = "default"'; decide bundle-namespace bundle 1 '.reasons | index("bundle_namespace")'

# 3. proof : Job relu = rendu et UID de création, pod du Job (même UID), spécification complète comparée.
bash "$render" --release "$release" --repo smadjapaul/kube-ops --pr 1 --head "$H" --base "$M" --envelope "$envelope" \
  --bundle-sha256 "$bsha" >"$tmp/job.json"
# Job et pod tels que l'API les rend : uid, statut, défauts du serveur de la liste fermée.
jq '. + {status: {succeeded: 1}} | .metadata.uid = "u-1"
  | .spec += {selector: {matchLabels: {"batch.kubernetes.io/controller-uid": "u-1"}}, completions: 1, parallelism: 1,
              completionMode: "NonIndexed", suspend: false, podReplacementPolicy: "TerminatingOrFailed"}
  | .spec.template.metadata.labels += {"batch.kubernetes.io/controller-uid": "u-1", "batch.kubernetes.io/job-name": .metadata.name}' \
  "$tmp/job.json" >"$tmp/job-live.json"
jq '{metadata: {name: (.metadata.name + "-x1"), ownerReferences: [{kind: "Job", name: .metadata.name, uid: "u-1"}]},
  spec: (.spec.template.spec + {dnsPolicy: "ClusterFirst", terminationGracePeriodSeconds: 30, nodeName: "n1",
    schedulerName: "default-scheduler", serviceAccount: "review-job", priority: 0, preemptionPolicy: "PreemptLowerPriority",
    tolerations: [{key: "node.kubernetes.io/not-ready", operator: "Exists", effect: "NoExecute", tolerationSeconds: 300}]}
    | .containers |= map(. + {terminationMessagePath: "/dev/termination-log", terminationMessagePolicy: "File",
                              imagePullPolicy: "IfNotPresent"})),
  status: {phase: "Succeeded", startTime: "2026-12-01T00:00:00Z",
    containerStatuses: [{name: "review", restartCount: 0, state: {terminated: {exitCode: 0, finishedAt: "2026-12-01T00:15:00Z"}}}]}}' \
  "$tmp/job.json" >"$tmp/pod.json"
proof_in() { # proof_in [filtre job] [filtre pod] [UID attendu]
  jq -n --slurpfile j "$tmp/job-live.json" --slurpfile p "$tmp/pod.json" --slurpfile e "$tmp/job.json" --arg uid "${3-u-1}" \
    --slurpfile cm "$tmp/cm.json" \
    "{job: (\$j[0] | ${1:-.}), pod: (\$p[0] | ${2:-.}), expected: \$e[0], expectedUid: \$uid, configMap: (\$cm[0] | ${4:-.})}" \
    >"$tmp/in.json"
}
proof_in; decide proof-ok proof 0 '.status == "PROVEN" and .jobUid == "u-1"'
cp "$tmp/out" "$tmp/proof.json"
proof_in '.' '.metadata.ownerReferences[0].uid = "u-2"'; decide proof-other-owner proof 1 '.reasons | index("pod_not_owned")'
proof_in '.' '.' 'u-9'; decide proof-other-uid proof 1 '.reasons | index("job_uid")'
proof_in 'del(.metadata.uid)' '.metadata.ownerReferences[0] |= del(.uid)'; decide proof-no-uid proof 1 '.reasons | index("job_uid")'
proof_in '.' '.' ''; rc=0; node "$runner" proof --input "$tmp/in.json" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "case=proof-empty-expected-uid rc=$rc"; cases=$((cases + 1))
# Toute différence de spécification compte, hors défauts du serveur de la liste fermée.
for mutation in '.spec.containers[0].image = "evil@sha256:'"$(printf 'e%.0s' $(seq 1 64))"'"' \
  '.spec.volumes += [{name: "k", secret: {secretName: "factory-review-github-app"}}]' \
  '.spec.ephemeralContainers = [{name: "debug"}]' '.spec.containers[0].args = ["--evil"]' \
  '.spec.containers[0].lifecycle = {postStart: {exec: {command: ["sh"]}}}' \
  '.spec.containers[0].startupProbe = {exec: {command: ["sh"]}}' \
  '.spec.volumes[0].configMap.items = [{key: "pr.diff", path: "task.md"}]' \
  '.spec.containers[0].volumeMounts[0].subPath = "x"' '.spec.hostAliases = [{ip: "10.0.0.1", hostnames: ["x"]}]' \
  '.spec.restartPolicy = "OnFailure"' '.spec.containers[0].workingDir = "/tmp"'; do
  proof_in '.' "$mutation"; decide "proof-pod: $mutation" proof 1 '.reasons | index("pod_spec_differs")'
  proof_in ".spec.template$mutation"; decide "proof-job: $mutation" proof 1 '.reasons | index("job_spec_changed")'
done
proof_in '.metadata.annotations["factory.review/nonce"] = "x"'; decide proof-annotation proof 1 '.reasons | index("job_annotations")'
# Le paquet relu au moment de la preuve doit avoir l'empreinte reçue par le Job.
proof_in '.' '.' 'u-1' '.data["pr.diff"] = "autre diff"'; decide proof-bundle-changed proof 1 '.reasons | index("bundle_changed")'
proof_in '.' '.' 'u-1' '.immutable = false'; decide proof-bundle-mutable proof 1 '.reasons | index("bundle_changed")'
proof_in '.' '.status.containerStatuses[0].restartCount = 1'; decide proof-restarted proof 1 '.reasons | index("pod_not_succeeded")'
proof_in '.' '.status.phase = "Failed"'; decide proof-failed proof 1 '.reasons | index("pod_not_succeeded")'
proof_in '.status = {succeeded: 1, failed: 1}'; decide proof-job-failed-once proof 1 '.reasons | index("job_not_succeeded")'

# 4. publish : preuve PROVEN du Job, enveloppe signée relue, PR relue, contrat complet du verdict.
job=$(jq -r '.metadata.name' "$tmp/job.json")
esha=$(printf '%s' "$envelope" | node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>console.log(require("crypto").createHash("sha256").update(s).digest("hex")))')
rec() { # rec [champ=valeur JSON]... : verdict conforme au contrat, puis surcharges
  local r
  r=$(jq -cn --arg t "$job" --arg h "$H" --arg m "$M" --arg n "$N" --arg s "$esha" '{schema: "factory.review-verdict/v1",
    task_id: $t, repo: "smadjapaul/kube-ops", pr: 1, head_sha: $h, base_sha: $m, envelope_sha256: $s, envelope_nonce: $n,
    role: "pr-reviewer", model: "text/strong", harness: "pi", bundle_ref: "ghcr.io/x/b@sha256:\("c" * 64)",
    bound_plan_sha: ("d" * 64), verdict: "approve", blocking: 0, escalate: false, escalation_reason: null, findings: [],
    findings_sha256: "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945", summary: "ok",
    reviewed_at: "2026-12-01T00:10:00Z"}')
  for kv in "$@"; do r=$(jq -c --argjson x "{${kv}}" '. + $x' <<<"$r"); done
  printf 'FACTORY_REVIEW_VERDICT=%s' "$r"
}
pub_in() { # pub_in <journal> [filtre de l'entrée]
  jq -n --arg log "$1" --rawfile task "$tmp/b/task.md" --slurpfile keys "$tmp/keys.json" --argjson now "$((NOW + 1200))" \
    --arg job "$job" --arg h "$H" --arg m "$M" --slurpfile proof "$tmp/proof.json" \
    '{log: $log, taskMd: $task, keys: $keys[0], now: $now, jobName: $job, expectedUid: "u-1", mergeBase: $m,
      proof: $proof[0], pr: {repo: "SmadjaPaul/kube-ops", number: 1, state: "open", base_ref: "main", head_sha: $h, merge_base: $m},
      policyBase: "main"}' | jq "${2:-.}" >"$tmp/in.json"
}
pub_in "début
$(rec)
fin"; decide publish-approve publish 0 ".event == \"APPROVE\" and .commit_id == \"$H\" and (.body | contains(\"FACTORY_REVIEW_VERDICT=\"))"
findings='[{"severity":"blocking","path":"a","title":"t"}]'
fsha=$(printf '%s' "$findings" | node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>console.log(require("crypto").createHash("sha256").update(s).digest("hex")))')
pub_in "$(rec '"verdict":"request_changes"' '"blocking":1' "\"findings\":$findings" "\"findings_sha256\":\"$fsha\"")"
decide publish-changes publish 0 '.event == "REQUEST_CHANGES"'
pub_in "$(rec '"verdict":"abstain"' '"escalate":true' '"escalation_reason":"sensible"')"; decide publish-abstain publish 0 '.event == "COMMENT"'
# Contrat complet avant publication (relecture de #2259) : rien de ce qui suit n'est publié.
for bad in '"schema":"junk"' '"role":"repo-worker"' '"blocking":5' '"escalate":true' '"extra":1' '"harness":"x"' \
  '"findings_sha256":"0000000000000000000000000000000000000000000000000000000000000000"' '"task_id":"autre"' \
  '"envelope_nonce":"ffffffffffffffffffffffffffffffff"' "\"head_sha\":\"$B\"" "\"base_sha\":\"$H\""; do
  pub_in "$(rec "$bad")"; decide "publish-refused: $bad" publish 1 '.publish == false and (.reason | startswith("verdict_"))'
done
pub_in "$(rec)
$(rec)"; decide publish-two-lines publish 1 '.reason == "verdict_count"'
pub_in "rien"; decide publish-none publish 1 '.reason == "verdict_count"'
pub_in "FACTORY_REVIEW_VERDICT={pas du json"; decide publish-json publish 1 '.reason == "verdict_malformed"'
# Préalables : preuve, UID, enveloppe signée, PR relue, fenêtre de date.
pub_in "$(rec)" '.proof.status = "NOT_PROVEN"'; decide publish-not-proven publish 1 '.reason == "job_not_proven"'
pub_in "$(rec)" '.expectedUid = "u-9"'; decide publish-other-uid publish 1 '.reason == "job_not_proven"'
pub_in "$(rec)" '.keys[0].spki = "MCowBQYDK2VwAyEAY+MgqH82mloMn0komz36L6yxzqKMVMbOLc530wQMhd0="'
decide publish-bad-signature publish 1 '.reason == "envelope_role_envelope_bad_signature"'
pub_in "$(rec)" '.taskMd += "ajout"'; decide publish-prompt-changed publish 1 '.reason == "envelope_role_envelope_prompt_mismatch"'
pub_in "$(rec)" '.now += 7200'; decide publish-envelope-expired publish 1 '.reason == "envelope_role_envelope_expired"'
pub_in "$(rec)" '.pr.state = "closed"'; decide publish-closed publish 1 '.reason == "pr_not_open_on_base"'
pub_in "$(rec)" '.pr.base_ref = "evil"'; decide publish-other-base publish 1 '.reason == "pr_not_open_on_base"'
pub_in "$(rec)" ".pr.head_sha = \"$B\""; decide publish-head-moved publish 1 '.reason == "head_moved"'
pub_in "$(rec)" ".pr.merge_base = \"$H\""; decide publish-base-moved publish 1 '.reason == "base_moved"'
pub_in "$(rec)" ".mergeBase = \"$H\" | .pr.merge_base = \"$H\""; decide publish-envelope-base publish 1 '.reason == "envelope_base_not_merge_base"'
pub_in "$(rec)" '.pr.number = 2'; decide publish-other-pr publish 1 '.reason == "envelope_not_for_this_pr"'
pub_in "$(rec '"reviewed_at":"2026-11-30T23:00:00Z"')"; decide publish-before-start publish 1 '.reason == "verdict_out_of_window"'
pub_in "$(rec '"reviewed_at":"2026-12-01T03:00:00Z"')"; decide publish-after-finish publish 1 '.reason == "verdict_out_of_window"'
# Champs obligatoires : une entrée incomplète ne publie jamais (code 2).
for drop in '.mergeBase' '.pr' '.pr.head_sha' '.proof' '.expectedUid' '.keys' '.taskMd' '.now' '.policyBase'; do
  pub_in "$(rec)" "del($drop)"; rc=0; node "$runner" publish --input "$tmp/in.json" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "case=publish-missing$drop rc=$rc"
  cases=$((cases + 1))
done
# Entrée illisible : code 2.
printf '{' >"$tmp/in.json"; rc=0; node "$runner" publish --input "$tmp/in.json" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "case=bad-input rc=$rc"; cases=$((cases + 1))

# PLT-909 : un run annulé ne bloque la revue que s'il n'est pas remplacé par un succès plus récent.
cat >"$tmp/green.mjs" <<'EOF'
const { checksGreen } = await import(process.argv[2]);
const head = "a".repeat(40);
const run = (id, conclusion, extra = {}) => ({ id, name: "lint", app: { id: 1 }, head_sha: head, status: "completed", conclusion, ...extra });
const list = (...runs) => ({ total_count: runs.length, check_runs: runs });
const cases = [
  ["all-success", list(run(1, "success"), run(2, "skipped", { name: "x" }), run(3, "neutral", { name: "y" })), true],
  ["cancelled-then-success", list(run(1, "cancelled"), run(2, "success")), true],
  ["cancelled-alone", list(run(1, "cancelled")), false],
  ["success-then-cancelled", list(run(1, "success"), run(2, "cancelled")), false],
  ["cancelled-other-name", list(run(1, "cancelled"), run(2, "success", { name: "test" })), false],
  ["cancelled-other-app", list(run(1, "cancelled"), run(2, "success", { app: { id: 2 } })), false],
  ["cancelled-no-app", list(run(1, "cancelled", { app: undefined }), run(2, "success", { app: undefined })), false],
  ["cancelled-other-head", list(run(1, "cancelled"), run(2, "success", { head_sha: "b".repeat(40) })), false],
  ["cancelled-then-skipped", list(run(1, "cancelled"), run(2, "skipped")), false],
  ["cancelled-then-running", list(run(1, "cancelled"), run(2, null, { status: "in_progress" })), false],
  ["failure-then-success", list(run(1, "failure"), run(2, "success")), false],
  ["timed-out-then-success", list(run(1, "timed_out"), run(2, "success")), false],
  ["running", list(run(1, "success"), run(2, null, { status: "queued" })), false],
  ["empty", list(), false],
  ["truncated", { total_count: 2, check_runs: [run(1, "success")] }, false],
];
for (const [name, checks, want] of cases) {
  if (checksGreen(checks, head) !== want) { console.log(name); process.exit(1); }
}
console.log(cases.length);
EOF
green="$(node "$tmp/green.mjs" "$(dirname "$runner")/review-runner-lib.mjs")" || fail "case=checks-green $green"
cases=$((cases + green))

echo "OPTIO_REVIEW_RUNNER=PASS cases=$cases"
