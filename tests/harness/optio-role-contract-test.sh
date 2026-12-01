#!/usr/bin/env bash
# PLT-676 : contrat partagé factory.optio-roles/v1 (agent-harness#139, tête 2e67523f,
# factory/contracts/optio-roles-v1.json, copié à l'identique dans tests/fixtures/).
# Le vérificateur et le signataire de kube-ops (scripts/optio/role-envelope.mjs) et le script de
# merge (scripts/optio/pi-merge.sh) rendent les mêmes résultats que le lanceur d'agent-harness.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fixture="$repo_root/tests/fixtures/optio-roles-v1.json"
envelope="$repo_root/scripts/optio/role-envelope.mjs"
merge="$repo_root/scripts/optio/pi-merge.sh"
if ! command -v jq >/dev/null || ! command -v node >/dev/null; then
  echo "OPTIO_ROLE_CONTRACT=BLOCKED reason=jq_or_node_required"; exit 2
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_ROLE_CONTRACT=FAIL $*" >&2; exit 1; }
cases=0

for list in check-bash-tests.list check-bash-tests-ci.list; do
  grep -qx 'tests/harness/optio-role-contract-test.sh' "$repo_root/scripts/$list" || fail "reason=not_listed list=$list"
done
# Copie à l'identique : changer le contrat exige de recopier le fichier d'agent-harness et ce hachage.
want=b8adb116e0cc061acc2d3d9450f046bea1a3a1eaa21e4994a3ecadf94a8ea20a
got=$(node -e 'const c=require("crypto"),f=require("fs");console.log(c.createHash("sha256").update(f.readFileSync(process.argv[1])).digest("hex"))' "$fixture")
[ "$got" = "$want" ] || fail "reason=fixture_changed sha256=$got"
grep -q 'PRIVATE KEY' "$fixture" && fail "reason=private_key_in_fixture"
jq -e '.contract == "factory.optio-roles/v1"' "$fixture" >/dev/null || fail "reason=contract"

now=$(jq -r '.now' "$fixture")
repo=$(jq -r '.repository' "$fixture")
task=$(jq -r '.task_id' "$fixture")
jq '.keys' "$fixture" >"$tmp/keys.json"
verify() { # verify <fichier task.md> [clés] [tâche]
  node "$envelope" verify --task-file "$1" --task-id "${3:-$task}" --keys "${2:-$tmp/keys.json}" \
    --repo "$repo" --now "$now"
}

# 5 enveloppes valides : rôle, empreinte et charge utile identiques au contrat.
n=$(jq '.envelopes.valid | length' "$fixture")
[ "$n" -eq 5 ] || fail "reason=valid_count n=$n"
for i in $(seq 0 $((n - 1))); do
  jq -j ".envelopes.valid[$i].task_md" "$fixture" >"$tmp/task.md"
  name=$(jq -r ".envelopes.valid[$i].name" "$fixture")
  verify "$tmp/task.md" >"$tmp/out" || fail "case=valid name=$name out=$(cat "$tmp/out")"
  jq -e --slurpfile f "$fixture" --argjson i "$i" '
    $f[0].envelopes.valid[$i].expected as $x
    | .envelope.role == $x.role and .envelope.sha256 == $x.sha256
      and (.envelope | del(.sha256)) == $x.payload' "$tmp/out" >/dev/null ||
    fail "case=valid name=$name out=$(cat "$tmp/out")"
  cases=$((cases + 1))
done

# 12 enveloppes invalides : refus avec la raison exacte du contrat.
n=$(jq '.envelopes.invalid | length' "$fixture")
[ "$n" -eq 12 ] || fail "reason=invalid_count n=$n"
for i in $(seq 0 $((n - 1))); do
  jq -j ".envelopes.invalid[$i].task_md" "$fixture" >"$tmp/task.md"
  name=$(jq -r ".envelopes.invalid[$i].name" "$fixture")
  reason=$(jq -r ".envelopes.invalid[$i].reason" "$fixture")
  rc=0; verify "$tmp/task.md" >"$tmp/out" || rc=$?
  [ "$rc" -eq 1 ] || fail "case=invalid name=$name rc=$rc"
  jq -e --arg r "$reason" '.ok == false and .reason == $r' "$tmp/out" >/dev/null ||
    fail "case=invalid name=$name want=$reason out=$(cat "$tmp/out")"
  cases=$((cases + 1))
done

# Signataire du dispatcher : une clé jetable, une enveloppe signée ici, la même vérification.
node -e '
const c = require("crypto"), f = require("fs");
const { publicKey, privateKey } = c.generateKeyPairSync("ed25519");
f.writeFileSync(process.argv[1], privateKey.export({ type: "pkcs8", format: "pem" }));
f.writeFileSync(process.argv[2], JSON.stringify([{ id: "fixture-1", spki: publicKey.export({ type: "spki", format: "der" }).toString("base64") }]));
' "$tmp/key.pem" "$tmp/own-keys.json"
jq '.envelopes.valid[0].expected.payload | del(.prompt_sha256)' "$fixture" >"$tmp/payload.json"
jq -j '.envelopes.valid[0].prompt_rest' "$fixture" >"$tmp/rest.txt"
line=$(node "$envelope" sign --payload "$tmp/payload.json" --prompt-rest "$tmp/rest.txt" --key "$tmp/key.pem")
{ printf '# Revue\n\n%s\n' "$line"; cat "$tmp/rest.txt"; printf '\n\n---\n*Optio Task ID: %s*\n' "$task"; } >"$tmp/signed.md"
verify "$tmp/signed.md" "$tmp/own-keys.json" >"$tmp/out" || fail "case=signer out=$(cat "$tmp/out")"
jq -e --slurpfile f "$fixture" '(.envelope | del(.sha256)) == $f[0].envelopes.valid[0].expected.payload' "$tmp/out" >/dev/null ||
  fail "case=signer reason=payload out=$(cat "$tmp/out")"
cases=$((cases + 1))
# La même enveloppe sous la clé du contrat : mauvaise signature ; sur une autre tâche : refus.
verify "$tmp/signed.md" >"$tmp/out" && fail "case=signer-foreign-key"
jq -e '.reason == "role_envelope_bad_signature"' "$tmp/out" >/dev/null || fail "case=signer-foreign-key out=$(cat "$tmp/out")"
verify "$tmp/signed.md" "$tmp/own-keys.json" other-task >"$tmp/out" && fail "case=signer-other-task"
jq -e '.reason == "invalid_task_file"' "$tmp/out" >/dev/null || fail "case=signer-other-task out=$(cat "$tmp/out")"
cases=$((cases + 2))

# 3 verdicts : pi-merge relit la ligne publiée dans la revue, champ pour champ, et ne merge que l'approbation.
head=$(jq -r '.verdict_context.headSha' "$fixture")
pr=$(jq -r '.envelopes.valid[0].expected.payload.pr' "$fixture")
bot='homelab-optio-factory[bot]'
rev='homelab-optio-reviewer[bot]'
jq -n '{owner: "smadjapaul", repos: [{name: "kube-ops", factory_merge: "policy"}]}' >"$tmp/release.json"
jq -n --arg bot "$bot" --arg rev "$rev" '{schema: 1, owner: "SmadjaPaul", base: "main", branch_prefix: "optio/",
  merge_method: "squash", workers: [$bot], reviewers: [$rev], scope_repos: ["kube-ops"], apply: false}' >"$tmp/policy.json"
jq -n --arg h "$head" --arg bot "$bot" --argjson pr "$pr" '{number: $pr, state: "open", merged: false, merged_at: null,
  draft: false, mergeable: true, mergeable_state: "clean", changed_files: 1, title: "feat: x", body: "",
  user: {login: $bot}, base: {ref: "main", repo: {full_name: "smadjapaul/kube-ops"}},
  head: {ref: "optio/task-1", sha: $h, repo: {full_name: "smadjapaul/kube-ops"}}}' >"$tmp/pull.json"
echo '[{"filename":"docs/x.md","additions":1,"deletions":0,"patch":"@@ -0,0 +1 @@"}]' >"$tmp/files.json"
jq -n --arg h "$head" '{sha: $h, truncated: false, tree: [{path: "docs/x.md", mode: "100644", type: "blob"}]}' >"$tmp/tree.json"
jq -n --arg h "$head" '{total_count: 1, check_runs: [{id: 1, name: "v1-contract", head_sha: $h,
  status: "completed", conclusion: "success", app: {id: 15368}}]}' >"$tmp/checks.json"
jq -n '[{type: "required_status_checks", parameters: {required_status_checks: [{context: "v1-contract", integration_id: 15368}]}}]' \
  >"$tmp/rules.json"
# Valeurs enregistrées par le dispatcher : tâche, merge-base et enveloppe de la revue approuvée du contrat.
mbase=$(jq -r '.verdict_context.merge_base' "$fixture")
esha=$(jq -r '.verdicts[0].record.envelope_sha256' "$fixture")
enonce=$(jq -r '.verdicts[0].record.envelope_nonce' "$fixture")
merge_record() { # merge_record <filtre jq du verdict dans le contrat> : publie le verdict dans une revue, juge
  jq --arg rev "$rev" --arg h "$head" \
    "[{id: 1, user: {login: \$rev}, state: \"APPROVED\", commit_id: \$h, submitted_at: \"2026-12-01T00:00:00Z\",
       body: (\"Revue\n\nFACTORY_REVIEW_VERDICT=\" + ($1 | tojson))}]" "$fixture" >"$tmp/reviews.json"
  rc=0
  bash "$merge" --repo smadjapaul/kube-ops --release "$tmp/release.json" --policy "$tmp/policy.json" \
    --pull "$tmp/pull.json" --files "$tmp/files.json" --reviews "$tmp/reviews.json" --checks "$tmp/checks.json" \
    --rules "$tmp/rules.json" --review-task-id "$task" --base-sha "$mbase" --head-sha "$head" \
    --envelope-sha256 "$esha" --envelope-nonce "$enonce" --tree "$tmp/tree.json" >"$tmp/out" 2>&1 || rc=$?
}
# 3 verdicts : relus champ pour champ ; seule l'approbation est mergeable, les deux autres ne le sont pas.
want_code=(none verdict_not_approve verdict_not_approve)
n=$(jq '.verdicts | length' "$fixture")
[ "$n" -eq 3 ] || fail "reason=verdict_count n=$n"
for i in 0 1 2; do
  name=$(jq -r ".verdicts[$i].name" "$fixture")
  merge_record ".verdicts[$i].record"
  jq -e --slurpfile f "$fixture" --argjson i "$i" '.verdict == $f[0].verdicts[$i].record' "$tmp/out" >/dev/null ||
    fail "case=verdict name=$name reason=not_rebuilt out=$(cat "$tmp/out")"
  if [ "$i" -eq 0 ]; then
    if [ "$rc" -ne 0 ] || ! jq -e '.decision == "merge"' "$tmp/out" >/dev/null; then
      fail "case=verdict name=$name rc=$rc out=$(cat "$tmp/out")"
    fi
  elif [ "$rc" -ne 1 ] || ! jq -e --arg c "${want_code[$i]}" \
    '.decision == "refuse" and any(.reasons[]; .code == $c)' "$tmp/out" >/dev/null; then
    fail "case=verdict name=$name want=${want_code[$i]} out=$(cat "$tmp/out")"
  fi
  cases=$((cases + 1))
done
# Tous les verdicts refusés du contrat : refus avec le code exact de checkVerdictRecord.
n=$(jq '.refused_verdicts | length' "$fixture")
[ "$n" -ge 11 ] || fail "reason=refused_count n=$n"
for i in $(seq 0 $((n - 1))); do
  name=$(jq -r ".refused_verdicts[$i].name" "$fixture")
  reason=$(jq -r ".refused_verdicts[$i].reason" "$fixture")
  merge_record ".refused_verdicts[$i].record"
  if [ "$rc" -ne 1 ] || ! jq -e --arg c "$reason" '.decision == "refuse" and any(.reasons[]; .code == $c)' "$tmp/out" >/dev/null; then
    fail "case=refused name=$name want=$reason rc=$rc out=$(cat "$tmp/out")"
  fi
  cases=$((cases + 1))
done
# Le port kube-ops du contrôle rend le même code que le contrat pour chaque vecteur, hors pi-merge.
for i in $(seq 0 $((n - 1))); do
  jq ".refused_verdicts[$i].record" "$fixture" >"$tmp/record.json"
  got=$(node "$repo_root/scripts/optio/review-verdict-check.mjs" --record "$tmp/record.json" --task-id "$task" \
    --repo "$repo" --pr "$pr" --envelope-sha256 "$esha" --envelope-nonce "$enonce" --head "$head" --merge-base "$mbase" || true)
  [ "$got" = "$(jq -r ".refused_verdicts[$i].reason" "$fixture")" ] || fail "case=check-port i=$i got=$got"
done
cases=$((cases + 1))

echo "OPTIO_ROLE_CONTRACT=PASS cases=$cases"
