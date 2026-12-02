#!/usr/bin/env bash
# PLT-676 : tests hors réseau de scripts/optio/pi-merge.sh (merge déterministe, sans modèle).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/pi-merge.sh"
command -v jq >/dev/null || { echo "OPTIO_PI_MERGE=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_PI_MERGE=FAIL $*" >&2; exit 1; }

grep -qx 'tests/harness/optio-pi-merge-test.sh' "$repo_root/scripts/check-bash-tests.list" ||
  fail "reason=not_listed"
grep -qx 'tests/harness/optio-pi-merge-test.sh' "$repo_root/scripts/check-bash-tests-ci.list" ||
  fail "reason=not_listed_ci"
# Aucun contournement : ni --admin, ni bypass, hors commentaires.
if grep -vE '^[[:space:]]*#' "$script" | grep -qiE -- '--admin|bypass'; then fail "reason=bypass_in_script"; fi
# Politique livrée : seul relecteur autorisé = l'App relecteur (lot 5c) ; le merge reste désactivé (apply:false).
jq -e '.reviewers == ["homelab-optio-reviewer[bot]"] and .workers == ["homelab-optio-factory[bot]"] and .scope_repos == ["kube-ops", "agent-harness"]
  and ([.required_checks["agent-harness"][].context] == ["validate", "policy-check", "gitleaks", "semgrep", "osv-scanner", "harness-score"])
  and .apply == false' \
  "$repo_root/scripts/optio/pi-merge-policy.json" >/dev/null || fail "reason=shipped_policy"

H=1111111111111111111111111111111111111111
B=3333333333333333333333333333333333333333
TASK=3f1c0c1e-0000-4000-8000-000000000001
OLD=2222222222222222222222222222222222222222
bot='homelab-optio-factory[bot]'
rev='homelab-optio-reviewer[bot]'

release="$tmp/release.json"
jq -n '{owner: "SmadjaPaul", repos: [
  {name: "kube-ops", factory_merge: "policy"}, {name: "website", factory_merge: "pr-only"},
  {name: "agent-harness", factory_merge: "policy"}]}' >"$release"
policy="$tmp/policy.json"
jq -n --arg rev "$rev" --arg bot "$bot" '{schema: 1, owner: "SmadjaPaul", base: "main",
  branch_prefix: "optio/", merge_method: "squash", workers: [$bot], reviewers: [$rev, "r2[bot]"],
  scope_repos: ["kube-ops", "website"], apply: true}' >"$policy"
jq -n '[{type: "pull_request"}, {type: "required_status_checks", parameters: {required_status_checks: [
  {context: "v1-contract", integration_id: 15368}, {context: "pr-scope-check", integration_id: 15368}]}}]' \
  >"$tmp/rules.json"

verdict() { # verdict [champ=valeur JSON]...
  local v
  # Schéma d'agent-harness docs/optio-pi-roles.md (#137).
  v=$(jq -cn --arg h "$H" '{schema: "factory.review-verdict/v1", task_id: "3f1c0c1e-0000-4000-8000-000000000001",
    repo: "smadjapaul/kube-ops", pr: 7, head_sha: $h, base_sha: "3333333333333333333333333333333333333333",
    envelope_sha256: ("a" * 64), envelope_nonce: ("b" * 32), role: "pr-reviewer", model: "text/strong",
    harness: "pi", bundle_ref: "ghcr.io/smadjapaul/factory-bundles@sha256:\("c" * 64)", bound_plan_sha: ("d" * 64),
    verdict: "approve", blocking: 0, escalate: false, escalation_reason: null, findings: [],
    findings_sha256: "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
    summary: "ok", reviewed_at: "2026-11-30T20:00:00Z"}')
  for kv in "$@"; do v=$(jq -c --argjson x "{${kv}}" '. + $x' <<<"$v"); done
  printf 'FACTORY_REVIEW_VERDICT=%s' "$v"
}
review() { # review <login> <état> <commit> <corps> [rang]
  jq -cn --arg l "$1" --arg s "$2" --arg c "$3" --arg b "$4" --argjson i "${5:-1}" \
    '{id: $i, user: {login: $l}, state: $s, commit_id: $c, body: $b,
      submitted_at: "2026-11-30T1\($i):00:00Z"}'
}
run() { # run <cas> <rc attendu> <motif attendu> [arguments en plus]
  local name=$1 want=$2 pattern=$3 rc=0
  shift 3
  "$script" --repo "${REPO:-SmadjaPaul/kube-ops}" --release "$release" --policy "${POLICY:-$policy}" \
    --pull "$tmp/pull.json" --files "$tmp/files.json" --reviews "$tmp/reviews.json" \
    --checks "$tmp/checks.json" --rules "$tmp/rules.json" --review-task-id "${RTASK:-$TASK}" --base-sha "${RBASE:-$B}" \
    --envelope-sha256 "${RESHA:-$(printf 'a%.0s' $(seq 1 64))}" --envelope-nonce "${RENONCE:-$(printf 'b%.0s' $(seq 1 32))}" --tree "$tmp/tree.json" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq "$want" ] || fail "case=$name rc=$rc want=$want out=$(cat "$tmp/out") err=$(tr '\n' ' ' <"$tmp/err")"
  grep -qF -- "$pattern" "$tmp/out" || fail "case=$name missing=$pattern out=$(cat "$tmp/out")"
  cases=$((cases + 1))
}
reset() {
  jq -n --arg h "$H" --arg bot "$bot" '{number: 7, state: "open", merged: false, merged_at: null,
    draft: false, mergeable: true, changed_files: 1, title: "feat: x", body: "Fixes PLT-1", mergeable_state: "clean", user: {login: $bot},
    base: {ref: "main", repo: {full_name: "SmadjaPaul/kube-ops"}},
    head: {ref: "optio/task-1", sha: $h, repo: {full_name: "SmadjaPaul/kube-ops"}}}' >"$tmp/pull.json"
  echo '[{"filename":"docs/x.md","additions":3,"deletions":1,"patch":"@@ -1 +1 @@"}]' >"$tmp/files.json"
  tree_for
  jq -n --arg h "$H" '{total_count: 3, check_runs: [
    {id: 1, name: "v1-contract", head_sha: $h, status: "completed", conclusion: "success", app: {id: 15368}},
    {id: 2, name: "pr-scope-check", head_sha: $h, status: "completed", conclusion: "success", app: {id: 15368}},
    {id: 3, name: "lint", head_sha: $h, status: "completed", conclusion: "skipped", app: {id: 15368}}]}' \
    >"$tmp/checks.json"
  echo "[$(review "$rev" APPROVED "$H" "Revue PASS
$(verdict)")]" >"$tmp/reviews.json"
}
# Arbre Git de la tête (git/trees/<tête>?recursive=1) : chaque fichier de la PR, mode TREE_MODE (100644).
tree_for() {
  jq --arg h "$H" --arg mode "${TREE_MODE:-100644}" --arg type "${TREE_TYPE:-blob}" \
    '{sha: $h, truncated: false, tree: [.[] | {path: .filename, mode: $mode, type: $type}]}' "$tmp/files.json" >"$tmp/tree.json"
}
files_are() { # files_are <JSON> : met aussi changed_files à jour ; patch factice si absent (sauf NOPATCH=1)
  if [ "${NOPATCH:-0}" = 1 ]; then printf '%s\n' "$1" >"$tmp/files.json"
  else jq 'map(. + {patch: (.patch // "@@ -0,0 +1 @@")})' <<<"$1" >"$tmp/files.json"; fi
  jq --argjson n "$(jq length <<<"$1")" '.changed_files = $n' "$tmp/pull.json" >"$tmp/p" && mv "$tmp/p" "$tmp/pull.json"
  tree_for
}
pull_set() { jq "$1" "$tmp/pull.json" >"$tmp/p" && mv "$tmp/p" "$tmp/pull.json"; }
checks_set() { jq "$1" "$tmp/checks.json" >"$tmp/c" && mv "$tmp/c" "$tmp/checks.json"; }
reviews_are() { printf '[%s]\n' "$(IFS=,; echo "$*")" >"$tmp/reviews.json"; }

cases=0

# Chemin nominal : essai sans écriture, commande liée à la tête exacte.
reset; run nominal 0 '"decision":"merge"'
grep -qF "\"sha=$H\"" "$tmp/out" || fail "case=nominal reason=sha_not_bound"
grep -qF '"applied":false' "$tmp/out" || fail "case=nominal reason=dry_run"

# --apply : appelle gh avec sha=<tête>, jamais --admin.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$GH_ARGS"
[ "${GH_FAIL:-0}" = 1 ] && { echo 'HTTP 409: Head branch was modified'; exit 1; }
echo '{"merged":true}'
EOF
chmod +x "$tmp/bin/gh"
export GH_ARGS="$tmp/gh-args"
reset; PATH="$tmp/bin:$PATH" run apply 0 '"applied":true' --apply
grep -qx "sha=$H" "$GH_ARGS" || fail "case=apply reason=sha_arg"
grep -qx 'repos/SmadjaPaul/kube-ops/pulls/7/merge' "$GH_ARGS" || fail "case=apply reason=endpoint"
if grep -q -- '--admin' "$GH_ARGS"; then fail "case=apply reason=admin"; fi
reset; GH_FAIL=1 PATH="$tmp/bin:$PATH" run apply-409 4 'merge_failed' --apply
rm -f "$GH_ARGS"
# Politique livrée : --apply refusé (isolation non prouvée), gh jamais appelé.
jq '.reviewers = ["homelab-optio-reviewer[bot]"] | .scope_repos = ["kube-ops"]' \
  "$repo_root/scripts/optio/pi-merge-policy.json" >"$tmp/shipped-armed.json"
reset; POLICY="$tmp/shipped-armed.json" PATH="$tmp/bin:$PATH" run apply-disabled 1 'apply_disabled' --apply
[ ! -e "$GH_ARGS" ] || fail "case=apply-disabled reason=gh_called"
POLICY="$tmp/shipped-armed.json" run dry-run-shipped 0 '"decision":"merge"'
# Refus : gh n'est jamais appelé.
reset; reviews_are "$(review "$rev" APPROVED "$OLD" "$(verdict)")"; PATH="$tmp/bin:$PATH" run apply-refused 1 'stale_review' --apply
[ ! -e "$GH_ARGS" ] || fail "case=apply-refused reason=gh_called"

# SHA : la revue doit porter sur la tête exacte ; la tête attendue doit être celle de l'API.
reset; reviews_are "$(review "$rev" APPROVED "$OLD" "$(verdict)")"; run stale-review 1 'stale_review'
reset; run head-moved 1 'head_moved' --head-sha "$OLD"
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict "\"head_sha\":\"$OLD\"")")"
run verdict-head 1 'verdict_head_mismatch'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"pr":8')")"; run verdict-pr 1 'verdict_envelope_mismatch'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"repo":"SmadjaPaul/other"')")"; run verdict-repo 1 'verdict_envelope_mismatch'

# Indépendance : commentaire libre, revue COMMENTED, worker auto-approuvé.
reset; reviews_are "$(review "$rev" COMMENTED "$H" "$(verdict)")"; run commented 1 'no_review'
reset; reviews_are "$(review "$bot" APPROVED "$H" "$(verdict)")"; run worker-verdict 1 '"security":true'
grep -qF 'worker_verdict' "$tmp/out" || fail "case=worker-verdict reason=code"
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict)")" "$(review "$bot" COMMENTED "$H" "$(verdict)" 2)"
run worker-extra-verdict 1 'worker_verdict'
reset; reviews_are "$(review someone APPROVED "$H" "$(verdict)")"; run other-identity 1 'no_review'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict)" 1)" "$(review "$rev" CHANGES_REQUESTED "$H" 'bloquant' 2)"
run reviewer-retracts 1 'review_not_approved'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict)" 1)" "$(review "$rev" DISMISSED "$H" '' 2)"
run review-dismissed 1 'review_not_approved'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict)")" "$(review SmadjaPaul CHANGES_REQUESTED "$OLD" non 2)"
run owner-veto 1 'owner_changes_requested'
reset
# Politique livrée : relecteur déclaré (lot 5c) mais apply:false, donc aucune fusion possible.
POLICY="$repo_root/scripts/optio/pi-merge-policy.json" run shipped-policy 0 '"apply_allowed":false'
jq --arg bot "$bot" '.reviewers = [$bot]' "$policy" >"$tmp/bad-policy.json"
reset; POLICY="$tmp/bad-policy.json" run overlapping-identities 2 'invalid_input'

# Contenu du verdict.
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"verdict":"request_changes"')")"; run verdict-fail 1 'verdict_not_approve'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"blocking":1')")"
run verdict-blocking 1 'verdict_findings_mismatch'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"schema":"factory.pr-verdict/v1"')")"; run verdict-schema 1 'verdict_malformed'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"verdict":"abstain"')")"; run verdict-abstain 1 'verdict_not_approve'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"escalate":true')")"; run verdict-escalate 1 'verdict_escalation_mismatch'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"role":"repair"')")"; run verdict-role 1 'verdict_malformed'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"envelope_sha256":null')")"; run verdict-no-envelope 1 'verdict_envelope_mismatch'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"blocking":"0"')")"; run verdict-blocking-text 1 'verdict_findings_mismatch'
reset; reviews_are "$(review "$rev" APPROVED "$H" 'LGTM')"; run verdict-absent 1 'verdict_missing'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict)
$(verdict)")"; run verdict-twice 1 'verdict_missing'
reset; reviews_are "$(review "$rev" APPROVED "$H" 'FACTORY_REVIEW_VERDICT={pas du json')"; run verdict-json 1 'verdict_malformed'

# Checks.
reset; checks_set '.check_runs |= map(select(.name != "v1-contract")) | .total_count = (.check_runs | length)'
run check-missing 1 'check_missing'
reset; checks_set '(.check_runs[] | select(.name == "v1-contract") | .conclusion) = "failure"'
run check-red 1 'check_not_green'
reset; checks_set '(.check_runs[] | select(.name == "lint")) |= (.status = "in_progress" | .conclusion = null)'
run check-pending 1 'check_pending'
reset; checks_set '(.check_runs[] | select(.name == "lint") | .conclusion) = "failure"'
run check-other-red 1 'check_failed'
reset; checks_set '(.check_runs[] | select(.name == "pr-scope-check") | .app.id) = 999'
run check-wrong-app 1 'check_missing'
reset; checks_set "(.check_runs[] | select(.name == \"v1-contract\") | .head_sha) = \"$OLD\""
run check-old-head 1 'check_missing'
reset; checks_set '.total_count = 150'; run checks-paginated 2 'invalid_input'
reset; echo '[{"type":"pull_request"}]' >"$tmp/rules.json"; run no-required 1 'no_required_checks'
jq -n '[{type: "required_status_checks", parameters: {required_status_checks: [
  {context: "v1-contract", integration_id: 15368}, {context: "pr-scope-check", integration_id: 15368}]}}]' \
  >"$tmp/rules.json"

# Dépôt sans protection serveur : les règles sont vides, la politique déclare les checks requis.
jq '.scope_repos += ["agent-harness"] | .required_checks = {"agent-harness": [
  {context: "v1-contract", integration_id: 15368}, {context: "pr-scope-check", integration_id: 15368}]}' \
  "$policy" >"$tmp/declared.json"
private() { # PR docs d agent-harness, règles vides
  reset; echo '[]' >"$tmp/rules.json"
  pull_set '.base.repo.full_name = "SmadjaPaul/agent-harness" | .head.repo.full_name = "SmadjaPaul/agent-harness"'
  reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"repo":"smadjapaul/agent-harness"')")"
}
private; REPO=SmadjaPaul/agent-harness POLICY="$tmp/declared.json" run declared-checks 0 '"decision":"merge"'
private; checks_set '.check_runs |= map(select(.name != "v1-contract")) | .total_count = (.check_runs | length)'
REPO=SmadjaPaul/agent-harness POLICY="$tmp/declared.json" run declared-missing 1 'check_missing'
private; checks_set '(.check_runs[] | select(.name == "pr-scope-check") | .app.id) = 999'
REPO=SmadjaPaul/agent-harness POLICY="$tmp/declared.json" run declared-wrong-app 1 'check_missing'
private; echo '[]' >"$tmp/reviews.json"; REPO=SmadjaPaul/agent-harness POLICY="$tmp/declared.json" run declared-no-review 1 'no_review'
jq 'del(.required_checks)' "$tmp/declared.json" >"$tmp/undeclared.json"
private; REPO=SmadjaPaul/agent-harness POLICY="$tmp/undeclared.json" run undeclared 1 'no_required_checks'
jq '.required_checks = {"agent-harness": [{context: "validate"}]}' "$tmp/declared.json" >"$tmp/unpinned.json"
private; REPO=SmadjaPaul/agent-harness POLICY="$tmp/unpinned.json" run unpinned-app 2 'invalid_input'
jq -n '[{type: "required_status_checks", parameters: {required_status_checks: [
  {context: "v1-contract", integration_id: 15368}, {context: "pr-scope-check", integration_id: 15368}]}}]' \
  >"$tmp/rules.json"

# Conflits et état de la PR.
reset; pull_set '.mergeable = null'; run mergeable-unknown 1 'not_mergeable'
reset; pull_set '.mergeable = false | .mergeable_state = "dirty"'; run conflict 1 'not_mergeable'
reset; pull_set '.mergeable_state = "blocked"'; run blocked 1 'not_clean'
reset; pull_set '.draft = true'; run draft 1 '"draft"'
reset; pull_set '.state = "closed"'; run closed 1 'not_open'
reset; pull_set '.base.ref = "dev"'; run base 1 'wrong_base'
reset; pull_set '.head.repo.full_name = "evil/kube-ops"'; run fork 1 '"fork"'
reset; pull_set '.head.ref = "claude/x"'; run branch 1 'not_factory_branch'
reset; pull_set '.user.login = "renovate[bot]"'; run author 1 'not_factory_author'

# Politique du dépôt et chemins réservés.
reset; REPO=SmadjaPaul/website run pr-only 1 'pr_only'
reset; REPO=SmadjaPaul/unknown run unknown-repo 1 'unknown_repo'
reset; REPO=Someone/kube-ops run other-owner 1 'unknown_repo'
reset; files_are '[{"filename":"scripts/optio/pi-merge.sh","additions":1,"deletions":0}]'
run reserved 1 'owner_reserved'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict)")" "$(review SmadjaPaul APPROVED "$H" ok 2)"
files_are '[{"filename":"docs/y.md","previous_filename":"k8s/bootstrap/y.md","additions":0,"deletions":0}]'
run reserved-even-owner-approved 1 'owner_reserved'
reset; files_are '[{"filename":"docs/x.md","additions":401,"deletions":0}]'
run too-big 1 'out_of_scope'
reset; files_are '[]'; run no-files 1 'no_files'

# Revue du 30/11 : MANDAT, dépôt sans liste de chemins réservés, refus d'un second relecteur,
# fichiers incomplets ou non entiers, plusieurs documents JSON.
reset; pull_set '.title = "MANDAT 50 : retrait"'; run mandat-title 1 'owner_reserved'
reset; pull_set '.body = "Contexte\nMANDAT (irréversible)"'; run mandat-body 1 'owner_reserved'
reset; REPO=SmadjaPaul/agent-harness run scope-unknown-repo 1 'scope_unknown'
reset; reviews_are "$(review r2[bot] CHANGES_REQUESTED "$H" non 1)" "$(review "$rev" APPROVED "$H" "$(verdict)" 2)"
run second-reviewer-veto 1 'reviewer_changes_requested'
reset; pull_set '.changed_files = 20'; run files-incomplete 2 'invalid_input'
reset; files_are '[{"filename":"scripts/optio/x.sh","additions":"nan","deletions":0}]'; run files-nan 2 'invalid_input'
reset; files_are '[{"filename":"scripts/optio/x.sh","additions":1e300,"deletions":0}]'; run files-huge 2 'invalid_input'
reset; cat "$tmp/reviews.json" "$tmp/reviews.json" >"$tmp/r2" && mv "$tmp/r2" "$tmp/reviews.json"
run multi-doc 2 'invalid_input'
reset; : >"$tmp/checks.json"; run empty-checks 2 'invalid_input'

# Relecture d'agent-harness#137 : tâche enregistrée, base, tout refus sur la tête bloque.
reset; RTASK=other-task run wrong-task 1 'verdict_task_mismatch'
reset; RBASE=4444444444444444444444444444444444444444 run base-moved 1 'verdict_base_mismatch'
reset; reviews_are "$(review "$rev" APPROVED "$H" "$(verdict '"base_sha":null')")"; run base-null 1 'verdict_base_mismatch'
reset; reviews_are "$(review "$rev" CHANGES_REQUESTED "$H" "$(verdict '"verdict":"request_changes","blocking":1')" 1)" \
  "$(review "$rev" APPROVED "$H" "$(verdict)" 2)"
run changes-then-approve 1 'head_changes_requested'
reset; reviews_are "$(review "$rev" COMMENTED "$H" "$(verdict '"verdict":"request_changes"')" 1)" \
  "$(review "$rev" APPROVED "$H" "$(verdict)" 2)"
run verdict-refusal-then-approve 1 'head_changes_requested'
reset; reviews_are "$(review SmadjaPaul CHANGES_REQUESTED "$H" non 1)" "$(review SmadjaPaul APPROVED "$H" ok 2)" \
  "$(review "$rev" APPROVED "$H" "$(verdict)" 3)"
run owner-changes-on-head 1 'head_changes_requested'
reset; reviews_are "$(review "$rev" CHANGES_REQUESTED "$OLD" non 1)" "$(review "$rev" APPROVED "$H" "$(verdict)" 2)"
run old-head-refusal 0 '"decision":"merge"'
reset; run no-task-id 2 'invalid_input' --review-task-id ''
reset; run short-base 2 'invalid_input' --base-sha abc

# Relecture de #2237 : chemins réservés à Paul au-delà de pr-scope-check, mandat sans casse, patch absent,
# enveloppe différente de celle enregistrée, essai d'une politique livrée sans merge possible.
for p in k8s/applications/x/AGENTS.md k8s/x/CLAUDE.md scripts/kubectl-ro.sh scripts/lib/kube-preflight.sh \
  scripts/agent-operator-token.sh scripts/check-bash-tests-ci.list package.json .pi/settings.json \
  docs/MANDAT-50.md docs/operations/mandats.md; do
  reset; files_are "[{\"filename\":\"$p\",\"additions\":1,\"deletions\":0}]"; run "reserved-$p" 1 'owner_reserved'
done
# Relecture 2 de #2237 (poc2/m2.sh) : réserve par catégories, sans casse.
for p in AGENTS.md agents.md k8s/x/AGENTS.md x/.claude/s.md .agents/skills/a.md x/.agents/skills/a.md \
  website/.agents/s.sh AGENTS.override.md CLAUDE.local.md .codex/config.toml scripts/select-v1-contract-roots.sh \
  scripts/gitleaks-scan.sh .gitleaks.toml scripts/policy-check.sh scripts/app-test-changed.sh \
  scripts/ci-install-tools.sh scripts/affected-tests.sh mise.toml .pre-commit-config.yaml scripts/oke-admin.sh \
  scripts/doppler-safe.sh scripts/bootstrap-cluster.sh scripts/post-merge-revert.sh scripts/verify-main-protection.py \
  tests/harness/arc-gitops-contract-test.sh tests/policies/x.yaml renovate.json docs/MaNdAt.md \
  k8s/x/Agents.MD website/package.json k8s/x/go.sum; do
  reset; files_are "[{\"filename\":\"$p\",\"additions\":1,\"deletions\":0}]"; run "reserved2-$p" 1 'owner_reserved'
done
# Première version : documentation seule ; tout k8s/** revient à Paul, quel que soit le nom du fichier.
reset; files_are '[{"filename":"docs/operations/factory-platform-pg2-restore.md","additions":1,"deletions":0}]'; run ordinary-doc 0 '"decision":"merge"'
for p in k8s/applications/media/jellyfin/deployment.yaml k8s/applications/media/jellyfin/argocd-app.yaml \
  k8s/applications/media/jellyfin/cluster-admin.yaml k8s/applications/media/jellyfin/httproute.yaml \
  k8s/applications/media/jellyfin/cronjob.yaml k8s/applications/media/jellyfin/cnpg-cluster.yaml docs/x.yaml docs/x.json; do
  reset; files_are "[{\"filename\":\"$p\",\"additions\":1,\"deletions\":0}]"; run "doc-only-$p" 1 'owner_reserved'
done
# Suppressions : un document réservé supprimé reste refusé ; un manifeste supprimé aussi.
for p in docs/operations/optio-review.md docs/decisions.md k8s/applications/media/jellyfin/pvc.yaml; do
  reset; files_are "[{\"filename\":\"$p\",\"status\":\"removed\",\"additions\":0,\"deletions\":5}]"
  jq '.tree = []' "$tmp/tree.json" >"$tmp/t" && mv "$tmp/t" "$tmp/tree.json"
  run "removed-$p" 1 'owner_reserved'
done
reset; files_are '[{"filename":"docs/old.md","status":"removed","additions":0,"deletions":5}]'
jq '.tree = []' "$tmp/tree.json" >"$tmp/t" && mv "$tmp/t" "$tmp/tree.json"; run removed-doc 0 '"decision":"merge"'
# Relecture 3 de #2251 : liste autorisée fermée ; tout chemin trouvé mergeable par la relecture est refusé.
for p in k8s/applications/platform/optio/kustomization.yaml k8s/applications/platform/optio/values.yaml \
  k8s/applications/platform/agentgateway/resources.yaml k8s/optional/github-actions-arc-kube-ops/egress-networkpolicy.yaml \
  k8s/optional/factory-review/networkpolicy.yaml k8s/applications/ai/agent-operator-access/scope.tsv \
  k8s/applications/media/x/RBAC.yaml images/arc-ci-runner/Dockerfile vendor/sub website/scripts/build.sh \
  docs/documentation-integrity.json pnpm-lock.yaml pyproject.toml k8s/applications/media/x/mise.toml \
  k8s/applications/media/x/kustomization.yaml k8s/applications/media/x/networkpolicy.yaml \
  k8s/applications/media/arc-x/deployment.yaml docs/operations/optio-x.md k8s/applications/media/x/secret.yaml; do
  reset; files_are "[{\"filename\":\"$p\",\"additions\":1,\"deletions\":0}]"; run "allowlist-$p" 1 'owner_reserved'
done
# Le site n'est jamais mergé seul : MDX et Markdown y sont compilés en JavaScript au build.
for p in website/docs/guide.mdx website/docs/guide.md website/docs/x/y.md; do
  reset; files_are "[{\"filename\":\"$p\",\"additions\":1,\"deletions\":0}]"; run "website-$p" 1 'owner_reserved'
done
reset; files_are '[{"filename":"website/docs/x.js","additions":1,"deletions":0}]'; run website-js 1 'owner_reserved'
# Mode de fichier : lien symbolique, sous-module, exécutable refusés même dans la liste autorisée.
for m in 120000:blob 160000:commit 100755:blob; do
  reset; TREE_MODE=${m%%:*} TREE_TYPE=${m#*:} files_are '[{"filename":"docs/x.md","additions":1,"deletions":0}]'
  run "mode-$m" 1 'file_mode'
done
reset; jq '.sha = "0000000000000000000000000000000000000000"' "$tmp/tree.json" >"$tmp/t" && mv "$tmp/t" "$tmp/tree.json"
run tree-other-head 2 'invalid_input'
reset; jq '.truncated = true' "$tmp/tree.json" >"$tmp/t" && mv "$tmp/t" "$tmp/tree.json"; run tree-truncated 2 'invalid_input'
reset; jq '.tree = []' "$tmp/tree.json" >"$tmp/t" && mv "$tmp/t" "$tmp/tree.json"; run tree-missing-file 1 'file_mode'
reset; files_are '[{"filename":"docs/y.md","previous_filename":".pi/x.json","additions":0,"deletions":0}]'
run reserved-renamed-from 1 'owner_reserved'
for t in "Mandat 50" "mandat 50" "MANDAT_50"; do reset; pull_set ".title = \"$t\""; run "mandat-$t" 1 'owner_reserved'; done
reset; NOPATCH=1 files_are '[{"filename":"docs/x.bin","additions":0,"deletions":0}]'; run patch-missing 1 'patch_missing'
reset; RENONCE=$(printf 'd%.0s' $(seq 1 32)) run other-nonce 1 'verdict_envelope_mismatch'
reset; RESHA=$(printf 'e%.0s' $(seq 1 64)) run other-envelope 1 'verdict_envelope_mismatch'
reset; run no-envelope-arg 2 'invalid_input' --envelope-nonce ''
jq '.reviewers = ["homelab-optio-reviewer[bot]"]' "$repo_root/scripts/optio/pi-merge-policy.json" >"$tmp/armed.json"
reset; POLICY="$tmp/armed.json" run shipped-dry-run 0 '"apply_allowed":false'

# Entrées illisibles : refus.
reset; echo '{' >"$tmp/reviews.json"; run bad-json 2 'invalid_input'
reset; pull_set '.head.sha = "abc"'; run short-sha 2 'invalid_input'
reset; run no-repo 2 'invalid_input' --repo ''

echo "OPTIO_PI_MERGE=PASS cases=$cases"
