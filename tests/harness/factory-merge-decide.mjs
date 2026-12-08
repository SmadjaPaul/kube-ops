// PLT-694 : preuves négatives de la décision du mergeur, hors réseau (instantanés construits à la main).
import assert from "node:assert/strict";
import { test } from "node:test";
import { allowedPath, evaluate, POLICY } from "../../scripts/optio/factory-merge-decide.mjs";
import { publish } from "../../scripts/optio/factory-review-publish.mjs";

const HEAD = "a".repeat(40);
const MAIN = "c".repeat(40);
const REPO = POLICY.repo;
const check = (name, app, extra = {}) => ({ id: 10, name, head_sha: HEAD, app: { id: app }, check_suite: { id: app }, status: "completed",
  conclusion: "success", output: { title: `${name}: pass` }, ...extra });

// Un monde mergeable ; chaque cas en casse une seule chose.
function world() {
  const required = Object.entries(POLICY.checks).map(([context, id]) => ({ context, integration_id: id }));
  const files = [{ filename: "docs/operations/note.md", status: "modified", additions: 2, deletions: 1, patch: "@@" }];
  return {
    pull: { number: 7, state: "open", merged: false, draft: false, title: "docs: note", body: null,
      mergeable: true, mergeable_state: "blocked", user: { ...POLICY.worker }, head: { sha: HEAD, ref: "optio/task-1", repo: { full_name: REPO } },
      base: { ref: "main", repo: { full_name: REPO } } },
    main: MAIN,
    compare: { status: "diverged", behind_by: 3, total_commits: 1, commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }] },
    // Résultat réel du merge (commit de test de GitHub), seule liste de fichiers jugée.
    merge: { parents: [{ sha: MAIN }, { sha: HEAD }], compare: { status: "ahead", files } },
    tree: { truncated: false, tree: [{ path: "docs/operations/note.md", type: "blob", mode: "100644" }] },
    reviews: [], events: [], others: [],
    checks: required.map((c) => check(c.context, c.integration_id)),
    rules: [{ type: "update", ruleset_id: 3 }, { type: "pull_request", ruleset_id: 1 }, { type: "non_fast_forward", ruleset_id: 2 },
      { type: "required_status_checks", ruleset_id: 1, parameters: { required_status_checks: required } }],
    rulesets: { 1: { current_user_can_bypass: "never" }, 2: { current_user_can_bypass: "never" }, 3: { current_user_can_bypass: "pull_requests_only" } },
  };
}

const review = (id, state, login = "someone") => ({ id, state, user: { login } });
const dismissed = (id, state, type) => ({ event: "review_dismissed", actor: type && { type }, dismissed_review: { review_id: id, state } });
const file = (w, filename, extra = {}) => {
  w.merge.compare.files[0] = { ...w.merge.compare.files[0], filename, ...extra };
  w.tree.tree[0].path = filename;
};
const verdict = (w) => w.checks.find((c) => c.name === "factory-review");
const required = (w, name) => w.checks.find((c) => c.name === name);

test("positif : mergeable, et une relance verte dans la même suite remplace un échec", () => {
  assert.deepEqual(evaluate(world()), []);
  const w = world();
  required(w, "docs-required").conclusion = "failure";
  w.checks.push(check("docs-required", 15368, { id: 11 }));
  assert.deepEqual(evaluate(w), []);
});

const refused = {
  // Un commit de merge fabriqué donne plusieurs bases : le diff d'une seule base cache ce qui sera annulé.
  merge_commit_in_branch: [(w) => { w.compare.commits[0].parents.push({ sha: "d".repeat(40) }); }, (w) => { delete w.compare.commits[0].parents; }],
  commits_unreadable: [(w) => { w.compare.total_commits = 2; }, (w) => { w.compare.commits = []; w.compare.total_commits = 0; }],
  merge_result_unproven: [(w) => { w.merge = null; }, (w) => { w.merge.parents[0].sha = "d".repeat(40); }, (w) => { w.merge.parents[1].sha = MAIN; },
    (w) => { w.merge.parents.push({ sha: "d".repeat(40) }); }, (w) => { w.merge.compare.status = "diverged"; }],
  base_changed: [(w) => { w.events = [{ event: "base_ref_changed" }]; }, (w) => { w.events = [{ event: "automatic_base_change_succeeded" }]; }],
  changes_requested_elsewhere: [(w) => { w.others = [{ reviews: [review(1, "CHANGES_REQUESTED")], events: [] }]; }],
  not_factory_author: [(w) => { w.pull.user = { login: POLICY.worker.login, id: 1 }; }],
  fork: [(w) => { w.pull.head.repo.full_name = "x/kube-ops"; }],
  wrong_base: [(w) => { w.pull.base.ref = "release"; }],
  owner_reserved: [(w) => { w.pull.body = "MANDAT 12"; }],
  not_mergeable: [(w) => { w.pull.mergeable = null; }, (w) => { w.pull.mergeable_state = "dirty"; }, (w) => { w.pull.mergeable_state = "behind"; }],
  base_behind: [(w) => { w.rules[3].parameters.strict_required_status_checks_policy = true; }],
  compare_unexpected: [(w) => { w.compare.status = "identical"; }, (w) => { w.main = undefined; }],
  compare_truncated: [(w) => { w.merge.compare.files = Array(300).fill(w.merge.compare.files[0]); }],
  path_outside_mandate: [(w) => file(w, "k8s/applications/x/deployment.yaml"), (w) => file(w, "docs/operations/optio-review.md"),
    (w) => file(w, "docs/a.md", { previous_filename: "AGENTS.md" }), (w) => file(w, "docs/operations/factory-merge.md"),
    (w) => file(w, "docs/operations/post-merge-verify.md"), (w) => file(w, "docs/operations/service-onboarding.md"),
    (w) => file(w, "docs/runbooks/agent-tooling-notes.md"), (w) => file(w, "docs/operations/cnpg-cluster-inventory.md")],
  out_of_scope: [(w) => file(w, "docs/a.md", { additions: 401 })],
  file_mode: [(w) => { w.tree.tree[0].mode = "120000"; }, (w) => { w.tree.truncated = true; }],
  patch_missing: [(w) => { delete w.merge.compare.files[0].patch; }],
  files_missing: [(w) => { w.merge.compare.files = []; }],
  changes_requested: [
    (w) => { w.reviews = [review(1, "CHANGES_REQUESTED"), review(2, "COMMENTED"), review(3, "APPROVED", "other")]; },
    (w) => { w.reviews = [review(1, "DISMISSED")]; w.events = [dismissed(1, "changes_requested", "Bot")]; },
    (w) => { w.reviews = [review(1, "DISMISSED")]; }, // écartée sans trace : bloque
    (w) => { w.reviews = [review(1, "CHANGES_REQUESTED"), review(2, "DISMISSED")]; w.events = [dismissed(2, "approved", "Bot")]; },
  ],
  "check_not_green:factory-review": [
    (w) => { w.checks = w.checks.filter((c) => c.name !== "factory-review"); },
    (w) => { verdict(w).app.id = 15368; }, // même nom, autre App : faux verdict
    (w) => { verdict(w).head_sha = "b".repeat(40); }, // verdict d'une ancienne tête
    (w) => { verdict(w).conclusion = "neutral"; },
    (w) => { w.checks.push(check("factory-review", 6102460, { id: 11, conclusion: "failure" })); }, // revue refaite : défavorable
    (w) => { w.checks.push(check("factory-review", 6102460, { id: 11, status: "in_progress", conclusion: null })); },
  ],
  verdict_not_pass: [(w) => { verdict(w).output.title = "factory-review: verdict_not_approve"; }],
  // Suite d'une PR leurre sur le même SHA : son vert, plus récent, ne masque pas l'échec.
  "check_not_green:docs-required": [(w) => {
    required(w, "docs-required").conclusion = "failure";
    w.checks.push(check("docs-required", 15368, { id: 11, check_suite: { id: 99 } }));
  }],
  check_failed_or_pending: [(w) => { w.checks.push(check("semgrep", 15368, { conclusion: "failure" })); }],
  merge_lock_missing: [(w) => { w.rules.shift(); }],
  merger_can_bypass: [(w) => { w.rulesets[1].current_user_can_bypass = "pull_requests_only"; }, (w) => { delete w.rulesets[2].current_user_can_bypass; }],
  merge_lock_bypass_unexpected: [(w) => { w.rulesets[3].current_user_can_bypass = "always"; }],
  merge_lock_not_isolated: [(w) => { w.rules[1].ruleset_id = 3; }],
  "rule_missing:factory-review": [(w) => { w.rules[3].parameters.required_status_checks.shift(); }],
  "rule_missing:pull_request": [(w) => { w.rules.splice(1, 1); }],
};
for (const [code, cases] of Object.entries(refused)) {
  test(`refus ${code} (${cases.length})`, () => {
    cases.forEach((mutate, index) => {
      const w = world();
      mutate(w);
      assert.ok(evaluate(w).includes(code), `${code} cas ${index}: ${JSON.stringify(evaluate(w))}`);
    });
  });
}

test("une demande de changement levée par son auteur ou écartée par un humain ne bloque plus", () => {
  for (const [reviews, events] of [[[review(1, "CHANGES_REQUESTED"), review(2, "APPROVED")], []],
    [[review(1, "DISMISSED")], [dismissed(1, "changes_requested", "User")]]]) {
    assert.deepEqual(evaluate({ ...world(), reviews, events }), []);
  }
});
test("une note ordinaire de docs/ reste dans le mandat", () => {
  assert.equal(allowedPath("docs/operations/note.md"), true);
});
test("contrat avec le publieur : le titre d'un refus n'est jamais « pass »", async () => {
  const patches = [];
  const fetchImpl = async (url, options) => {
    if (options.method === "PATCH") patches.push(JSON.parse(options.body));
    return new Response(JSON.stringify(options.method === "POST" ? { id: 1, app: { id: 6102460, slug: "smadja-merge-gate" } } : {}));
  };
  await publish({ repo: REPO, pr: 7, head: HEAD, appId: 6102460, token: "test-token", fetchImpl, record: null });
  assert.match(patches[0].output.title, /^factory-review: (?!pass$)/);
});
