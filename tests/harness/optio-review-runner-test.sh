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

# CronJob : suspendu, jeton projeté explicite et court, aucun Secret, image Pi de la release, ndots:1.
kustomize build "$repo_root/k8s/optional/factory-review" | yq -o=json eval-all '[.]' - |
  jq '[.[] | select(.kind == "CronJob")]' >"$tmp/cj.json"
pod='.[0].spec.jobTemplate.spec.template.spec'
image=$(jq -r '.pi.image' "$release")
for check in '.[0].spec.suspend == true' '.[0].metadata.namespace == "factory-review-control"' \
  "$pod.serviceAccountName == \"review-runner\" and $pod.automountServiceAccountToken == false" \
  "[$pod.volumes[] | select(.projected) | .projected.sources[] | select(.serviceAccountToken) | .serviceAccountToken.expirationSeconds] == [3600]" \
  "[$pod.volumes[] | keys[] | select(. != \"name\")] | all(IN(\"projected\", \"emptyDir\"))" \
  "[$pod.volumes[] | select(.projected) | .projected.sources[] | keys[0]] | all(IN(\"serviceAccountToken\", \"configMap\"))" \
  "[$pod.containers[], $pod.initContainers[] | .image] | all(. == \"$image\")" \
  "$pod.dnsConfig.options == [{\"name\": \"ndots\", \"value\": \"1\"}]" \
  "[$pod.containers[], $pod.initContainers[] | .env[]? | select(.valueFrom)] | length == 0" \
  "[$pod.containers[], $pod.initContainers[] | .envFrom // []] | flatten | length == 0" \
  "$pod.containers[0].command[-1] == \"run\"" \
  "[$pod.containers[], $pod.initContainers[] | .securityContext | .readOnlyRootFilesystem == true and .allowPrivilegeEscalation == false] | all"; do
  jq -e "$check" "$tmp/cj.json" >/dev/null || fail "case=cronjob check=$check"
  cases=$((cases + 1))
done
# `run` n'est pas câblé : échec fermé, code 3.
rc=0; node "$runner" run >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 3 ] || fail "case=run-not-wired rc=$rc"; cases=$((cases + 1))

# 1. plan.
H=1111111111111111111111111111111111111111
B=2222222222222222222222222222222222222222
cand() { # cand <numéro> [champ=valeur JSON]...
  local c
  c=$(jq -cn --argjson n "$1" --arg h "$H" --arg b "$B" '{repo: "SmadjaPaul/kube-ops", number: $n, head_sha: $h,
    merge_base: $b, author: "homelab-optio-factory[bot]", head_ref: "optio/task-1", head_repo: "SmadjaPaul/kube-ops",
    draft: false, checks_green: true}')
  shift
  for kv in "$@"; do c=$(jq -c --argjson x "{${kv}}" '. + $x' <<<"$c"); done
  printf '%s' "$c"
}
plan_in() { # plan_in <candidats JSON> [jobs JSON]
  # Mêmes champs que scripts/optio/pi-merge-policy.json (workers, branch_prefix).
  jq -n --argjson c "$1" --argjson j "${2:-{\"items\":[]\}}" --slurpfile r "$release" \
    '{candidates: $c, jobs: $j, policy: {workers: ["homelab-optio-factory[bot]"], branch_prefix: "optio/"},
      release: $r[0], max: 2}' >"$tmp/in.json"
}
plan_in "[$(cand 1)]"; decide plan-ok plan 0 '.reviews == [{"repo": "smadjapaul/kube-ops", "number": 1, "head": "1111111111111111111111111111111111111111", "base": "2222222222222222222222222222222222222222"}]'
plan_in "[$(cand 1 '"draft":true'),$(cand 2 '"checks_green":false'),$(cand 3 '"author":"x"'),$(cand 4 '"head_ref":"claude/x"'),$(cand 5 '"head_repo":"evil/kube-ops"'),$(cand 6 '"repo":"SmadjaPaul/website"'),$(cand 7 '"repo":"Other/kube-ops"'),$(cand 8 '"head_sha":"abc"')]"
decide plan-refusals plan 1 '[.skipped[].reason] == ["draft", "checks_not_green", "not_factory_author", "not_factory_branch", "fork", "pr_only", "unknown_repo", "invalid_sha"]'
plan_in "[$(cand 1)]" "{\"items\":[{\"metadata\":{\"labels\":{\"factory.review/pr\":\"1\",\"factory.review/head\":\"$H\"}}}]}"
decide plan-already-started plan 1 '.skipped[0].reason == "already_started"'
plan_in "[$(cand 1),$(cand 2),$(cand 3)]"; decide plan-limit plan 0 '(.reviews | length) == 2 and .skipped[0].reason == "pass_limit"'

# 2. bundle : relu après création.
N=0123456789abcdef0123456789abcdef
payload=$(jq -cn --arg h "$H" --arg b "$B" --arg n "$N" '{v: 1, kid: "k", role: "pr-reviewer", repo: "smadjapaul/kube-ops",
  pr: 1, head: $h, base: $b, model: "text/strong", iat: 1, exp: 2, nonce: $n, prompt_sha256: ("a" * 64)}')
envelope="FACTORY_ROLE_ENVELOPE=v1.$(printf '%s' "$payload" | base64 | tr -d '\n=' | tr '+/' '-_').$(printf 'A%.0s' $(seq 1 86))"
mkdir -p "$tmp/b"; printf 'diff --git a/x b/x\n' >"$tmp/b/pr.diff"; printf '%s\nConsigne.\n' "$envelope" >"$tmp/b/task.md"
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

# 3. proof : Job relu identique au rendu, pod du Job, réussi une fois.
bash "$render" --release "$release" --repo smadjapaul/kube-ops --pr 1 --head "$H" --base "$B" --envelope "$envelope" \
  --bundle-sha256 "$bsha" >"$tmp/job.json"
# Job et pod tels que l'API les rend : uid, statut, valeurs par défaut ajoutées.
jq '. + {status: {succeeded: 1}} | .metadata.uid = "u-1"' "$tmp/job.json" >"$tmp/job-live.json"
jq '{metadata: {name: (.metadata.name + "-x1"), ownerReferences: [{kind: "Job", name: .metadata.name, uid: "u-1"}]},
  spec: (.spec.template.spec + {dnsPolicy: "ClusterFirst", terminationGracePeriodSeconds: 30, nodeName: "n1"}),
  status: {phase: "Succeeded", startTime: "2026-12-01T00:00:00Z",
    containerStatuses: [{name: "review", restartCount: 0, state: {terminated: {exitCode: 0}}}]}}' "$tmp/job.json" >"$tmp/pod.json"
proof_in() { # proof_in [filtre job] [filtre pod]
  jq -n --slurpfile j "$tmp/job-live.json" --slurpfile p "$tmp/pod.json" --slurpfile e "$tmp/job.json" \
    "{job: (\$j[0] | ${1:-.}), pod: (\$p[0] | ${2:-.}), expected: \$e[0]}" >"$tmp/in.json"
}
proof_in; decide proof-ok proof 0 '.status == "PROVEN"'
proof_in '.' '.metadata.ownerReferences[0].uid = "u-2"'; decide proof-other-owner proof 1 '.reasons | index("pod_not_owned")'
proof_in '.' '.spec.containers[0].image = "evil@sha256:'"$(printf 'e%.0s' $(seq 1 64))"'"'; decide proof-pod-image proof 1 '.reasons | index("pod_spec_differs")'
proof_in '.' '.spec.volumes += [{name: "k", secret: {secretName: "factory-review-github-app"}}]'; decide proof-pod-secret proof 1 '.reasons | index("pod_spec_differs")'
proof_in '.' '.spec.ephemeralContainers = [{name: "debug"}]'; decide proof-ephemeral proof 1 '.reasons | index("pod_spec_differs")'
proof_in '.spec.template.spec.containers[0].env += [{name: "X", value: "y"}]'; decide proof-job-changed proof 1 '.reasons | index("job_spec_changed")'
proof_in '.metadata.annotations["factory.review/nonce"] = "x"'; decide proof-annotation proof 1 '.reasons | index("job_annotations")'
proof_in '.' '.status.containerStatuses[0].restartCount = 1'; decide proof-restarted proof 1 '.reasons | index("pod_not_succeeded")'
proof_in '.' '.status.phase = "Failed"'; decide proof-failed proof 1 '.reasons | index("pod_not_succeeded")'
proof_in '.status = {succeeded: 1, failed: 1}'; decide proof-job-failed-once proof 1 '.reasons | index("job_not_succeeded")'

# 4. publish : une ligne de verdict liée à ce Job, à cette enveloppe, à cette tête.
job=$(jq -r '.metadata.name' "$tmp/job.json")
esha=$(printf 'c%.0s' $(seq 1 64))
rec() { # rec [champ=valeur JSON]... : verdict du Job
  local r
  r=$(jq -cn --arg t "$job" --arg h "$H" --arg b "$B" --arg n "$N" --arg s "$esha" '{schema: "factory.review-verdict/v1",
    task_id: $t, repo: "smadjapaul/kube-ops", pr: 1, head_sha: $h, base_sha: $b, envelope_sha256: $s, envelope_nonce: $n,
    role: "pr-reviewer", verdict: "approve", reviewed_at: "2026-12-01T00:10:00Z"}')
  for kv in "$@"; do r=$(jq -c --argjson x "{${kv}}" '. + $x' <<<"$r"); done
  printf 'FACTORY_REVIEW_VERDICT=%s' "$r"
}
pub_in() { # pub_in <journal> [tête actuelle]
  jq -n --arg log "$1" --arg job "$job" --arg h "$H" --arg b "$B" --arg n "$N" --arg s "$esha" --arg cur "${2:-$H}" \
    '{log: $log, jobName: $job, currentHead: $cur, podStartedAt: "2026-12-01T00:00:00Z",
      envelope: {repo: "smadjapaul/kube-ops", pr: 1, head: $h, base: $b, nonce: $n, sha256: $s}}' >"$tmp/in.json"
}
pub_in "début
$(rec)
fin"; decide publish-approve publish 0 ".event == \"APPROVE\" and .commit_id == \"$H\" and (.body | contains(\"FACTORY_REVIEW_VERDICT=\"))"
pub_in "$(rec '"verdict":"request_changes"')"; decide publish-changes publish 0 '.event == "REQUEST_CHANGES"'
pub_in "$(rec '"verdict":"abstain"')"; decide publish-abstain publish 0 '.event == "COMMENT"'
pub_in "$(rec)
$(rec)"; decide publish-two-lines publish 1 '.reason == "verdict_count"'
pub_in "rien"; decide publish-none publish 1 '.reason == "verdict_count"'
pub_in "$(rec '"task_id":"autre"')"; decide publish-other-task publish 1 '.reason == "verdict_task_mismatch"'
pub_in "$(rec '"envelope_nonce":"ffffffffffffffffffffffffffffffff"')"; decide publish-nonce publish 1 '.reason == "verdict_envelope_mismatch"'
pub_in "$(rec "\"head_sha\":\"$B\"")"; decide publish-head publish 1 '.reason == "verdict_head_mismatch"'
pub_in "$(rec "\"base_sha\":\"$H\"")"; decide publish-base publish 1 '.reason == "verdict_base_mismatch"'
pub_in "$(rec)" "$B"; decide publish-head-moved publish 1 '.reason == "head_moved"'
pub_in "$(rec '"reviewed_at":"2026-11-30T23:00:00Z"')"; decide publish-before-start publish 1 '.reason == "verdict_before_start"'
pub_in "FACTORY_REVIEW_VERDICT={pas du json"; decide publish-json publish 1 '.reason == "verdict_malformed"'
pub_in "$(rec '"verdict":"ok"')"; decide publish-unknown-verdict publish 1 '.reason == "verdict_malformed"'
# Entrée illisible : code 2.
printf '{' >"$tmp/in.json"; rc=0; node "$runner" publish --input "$tmp/in.json" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "case=bad-input rc=$rc"; cases=$((cases + 1))

echo "OPTIO_REVIEW_RUNNER=PASS cases=$cases"
