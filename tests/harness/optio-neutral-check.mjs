// Montée Optio 0.30.0 : Optio compte un check `neutral` comme réussi. Chez nous `factory-review-attempt` en `neutral`
// veut dire « essai sans verdict ». Preuve hors réseau : il ne remplace jamais `factory-review` pour le mergeur.
import assert from "node:assert/strict";
import { test } from "node:test";
import { evaluate, POLICY } from "../../scripts/optio/factory-merge-decide.mjs";
import { ATTEMPT_CHECK } from "../../scripts/optio/factory-review-gate.mjs";

// #2960 remplace `POLICY.worker` par la liste `POLICY.workers` : le test accepte les deux formes.
const WORKER = POLICY.worker ?? POLICY.workers.find((author) => author.prefix === "optio/");
const HEAD = "a".repeat(40);
const MAIN = "c".repeat(40);
const REVIEW = "factory-review";
const check = (name, app, extra = {}) => ({ id: 10, name, head_sha: HEAD, app: { id: app }, check_suite: { id: app },
  status: "completed", conclusion: "success", output: { title: `${name}: pass` }, ...extra });
const required = Object.entries(POLICY.checks).map(([context, id]) => ({ context, integration_id: id }));
const attempt = check(ATTEMPT_CHECK, POLICY.checks[REVIEW], { id: 11, conclusion: "neutral" });

const world = (checks) => ({
  pull: { number: 7, state: "open", merged: false, draft: false, title: "docs: note", body: null, mergeable: true,
    mergeable_state: "blocked", user: { login: WORKER.login, id: WORKER.id },
    head: { sha: HEAD, ref: "optio/task-1", repo: { full_name: POLICY.repo } },
    base: { ref: "main", repo: { full_name: POLICY.repo } } },
  main: MAIN,
  compare: { status: "diverged", behind_by: 3, total_commits: 1, commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }] },
  merge: { files: [{ filename: "docs/architecture/note.md", removed: false, mode: "100644", binary: false, additions: 2, deletions: 1 }] },
  reviews: [], events: [], comments: [], others: [], checks,
  rules: [{ type: "update", ruleset_id: 3 }, { type: "pull_request", ruleset_id: 1 }, { type: "non_fast_forward", ruleset_id: 2 },
    { type: "required_status_checks", ruleset_id: 1, parameters: { required_status_checks: required } }],
  rulesets: { 1: { current_user_can_bypass: "never" }, 2: { current_user_can_bypass: "never" },
    3: { current_user_can_bypass: "pull_requests_only" } },
});
const all = required.map((c) => check(c.context, c.integration_id));
const withoutVerdict = all.filter((c) => c.name !== REVIEW);

test("témoin : verdict favorable présent, l'essai neutral ne gêne pas", () => {
  assert.deepEqual(evaluate(world([...all, attempt])), []);
});

test("essai neutral sans verdict : refusé, seule raison le verdict absent", () => {
  assert.deepEqual(evaluate(world([...withoutVerdict, attempt])), [`check_not_green:${REVIEW}`]);
});

test("verdict lui-même neutral : refusé", () => {
  const neutral = check(REVIEW, POLICY.checks[REVIEW], { conclusion: "neutral" });
  assert.ok(evaluate(world([...withoutVerdict, neutral, attempt])).includes(`check_not_green:${REVIEW}`));
});
