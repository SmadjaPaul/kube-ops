// PLT-694 : preuves négatives du mergeur, hors réseau (API GitHub simulée ; aucun dépôt réel touché).
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { test } from "node:test";
import { POLICY, run } from "../../scripts/optio/factory-merge.mjs";
import { publish } from "../../scripts/optio/factory-review-publish.mjs";

const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const HEAD = "a".repeat(40);
const REPO = POLICY.repo;
const check = (name, app, extra = {}) => ({ id: 10, name, head_sha: HEAD, app: { id: app }, status: "completed", conclusion: "success",
  output: { title: `${name}: pass` }, ...extra });

// Un monde mergeable ; chaque cas en casse une seule chose.
function world() {
  const required = Object.entries(POLICY.checks).map(([context, id]) => ({ context, integration_id: id }));
  return {
    permissions: { contents: "write", pull_requests: "write", checks: "read", metadata: "read" },
    pull: { number: 7, state: "open", merged: false, draft: false, title: "docs: note", body: null, changed_files: 1,
      mergeable: true, mergeable_state: "blocked", user: { ...POLICY.worker }, head: { sha: HEAD, ref: "optio/task-1", repo: { full_name: REPO } },
      base: { ref: "main", repo: { full_name: REPO } } },
    files: [{ filename: "docs/operations/note.md", status: "modified", additions: 2, deletions: 1, patch: "@@" }],
    tree: { truncated: false, tree: [{ path: "docs/operations/note.md", type: "blob", mode: "100644" }] },
    reviews: [],
    checks: required.map((c) => check(c.context, c.integration_id)),
    rules: [{ type: "update", ruleset_id: 3 }, { type: "pull_request", ruleset_id: 1 }, { type: "non_fast_forward", ruleset_id: 2 },
      { type: "required_status_checks", ruleset_id: 1, parameters: { required_status_checks: required } }],
    rulesets: { 1: { current_user_can_bypass: "never" }, 2: { current_user_can_bypass: "never" }, 3: { current_user_can_bypass: "pull_requests_only" } },
    behind: 3, mergeStatus: 200,
  };
}

async function pass(w, { mode = "enabled", appId = POLICY.mergerAppId, between } = {}) {
  const writes = [];
  const grants = [];
  let reads = 0;
  const reply = (body) => new Response(JSON.stringify(body));
  const fetchImpl = async (url, options) => {
    const { pathname } = new URL(url);
    if (pathname.endsWith("/installation")) return reply({ id: 1, permissions: w.permissions });
    if (pathname.endsWith("/access_tokens")) { grants.push(JSON.parse(options.body)); return reply({ token: "test-token" }); }
    if (options.method !== "GET") {
      writes.push({ method: options.method, pathname, body: JSON.parse(options.body) });
      return w.mergeStatus === 200 ? reply({ merged: true }) : new Response("{}", { status: w.mergeStatus });
    }
    if (pathname.endsWith("/pulls")) return reply([w.pull]);
    if (pathname.endsWith("/pulls/7")) { if (++reads === 2) between?.(w); return reply(w.pull); }
    if (pathname.endsWith("/files")) return reply(w.files);
    if (pathname.endsWith("/reviews")) return reply(w.reviews);
    if (pathname.includes("/git/trees/")) return reply(w.tree);
    if (pathname.endsWith("/check-runs")) return reply({ total_count: w.total ?? w.checks.length, check_runs: w.checks });
    if (pathname.includes("/rules/branches/")) return reply(w.rules);
    if (pathname.includes("/rulesets/")) return reply(w.rulesets[pathname.split("/").pop()]);
    if (pathname.includes("/compare/")) return reply({ behind_by: w.behind });
    throw new Error(`unexpected ${pathname}`);
  };
  const done = await run({ mode, appId, pem, fetchImpl });
  return { done, writes, grants };
}

const review = (id, state, login = "someone") => ({ id, state, user: { login } });
const file = (w, filename, extra = {}) => {
  w.files[0] = { ...w.files[0], filename, ...extra };
  w.tree.tree[0].path = filename;
};
const verdict = (w) => w.checks.find((c) => c.name === "factory-review");

test("positif : un seul merge, SHA attendu, squash, jeton borné au dépôt", async () => {
  const { done, writes, grants } = await pass(world());
  assert.equal(done[0].decision, "merged", JSON.stringify(done));
  assert.deepEqual(writes, [{ method: "PUT", pathname: `/repos/${REPO}/pulls/7/merge`, body: { sha: HEAD, merge_method: "squash" } }]);
  assert.deepEqual(grants[0], { repositories: ["kube-ops"], permissions: { checks: "read", contents: "write", pull_requests: "write" } });
});

const refused = {
  not_factory_author: [(w) => { w.pull.user = { login: POLICY.worker.login, id: 1 }; }],
  fork: [(w) => { w.pull.head.repo.full_name = "x/kube-ops"; }],
  wrong_base: [(w) => { w.pull.base.ref = "release"; }],
  owner_reserved: [(w) => { w.pull.body = "MANDAT 12"; }],
  not_mergeable: [(w) => { w.pull.mergeable = null; }, (w) => { w.pull.mergeable_state = "dirty"; }, (w) => { w.pull.mergeable_state = "behind"; }],
  base_behind: [(w) => { w.rules[3].parameters.strict_required_status_checks_policy = true; }],
  path_outside_mandate: [(w) => file(w, "k8s/applications/x/deployment.yaml"), (w) => file(w, "docs/operations/optio-review.md"),
    (w) => file(w, "docs/a.md", { previous_filename: "AGENTS.md" })],
  out_of_scope: [(w) => file(w, "docs/a.md", { additions: 401 })],
  file_mode: [(w) => { w.tree.tree[0].mode = "120000"; }, (w) => { w.tree.truncated = true; }],
  patch_missing: [(w) => { delete w.files[0].patch; }],
  files_incomplete: [(w) => { w.pull.changed_files = 2; }],
  changes_requested: [(w) => { w.reviews = [review(1, "CHANGES_REQUESTED"), review(2, "COMMENTED"), review(3, "APPROVED", "other")]; }],
  "check_not_green:factory-review": [
    (w) => { w.checks = w.checks.filter((c) => c.name !== "factory-review"); },
    (w) => { verdict(w).app.id = 15368; }, // même nom, autre App : faux verdict
    (w) => { verdict(w).head_sha = "b".repeat(40); }, // verdict d'une ancienne tête
    (w) => { verdict(w).conclusion = "neutral"; },
    (w) => { w.checks.push(check("factory-review", 6102460, { id: 11, conclusion: "failure" })); }, // revue refaite : défavorable
    (w) => { w.checks.push(check("factory-review", 6102460, { id: 11, status: "in_progress", conclusion: null })); },
  ],
  verdict_not_pass: [(w) => { verdict(w).output.title = "factory-review: verdict_not_approve"; }],
  "check_not_green:v1-contract": [(w) => { w.checks.find((c) => c.name === "v1-contract").conclusion = "failure"; }],
  check_failed_or_pending: [(w) => { w.checks.push(check("semgrep", 15368, { conclusion: "failure" })); }],
  merge_lock_missing: [(w) => { w.rules.shift(); }],
  merger_can_bypass: [(w) => { w.rulesets[1].current_user_can_bypass = "pull_requests_only"; }, (w) => { delete w.rulesets[2].current_user_can_bypass; }],
  merge_lock_bypass_unexpected: [(w) => { w.rulesets[3].current_user_can_bypass = "always"; }],
  merge_lock_not_isolated: [(w) => { w.rules[1].ruleset_id = 3; }],
  "rule_missing:factory-review": [(w) => { w.rules[3].parameters.required_status_checks.shift(); }],
  "rule_missing:pull_request": [(w) => { w.rules.splice(1, 1); }],
  list_incomplete: [(w) => { w.total = 99; }],
};
for (const [code, cases] of Object.entries(refused)) {
  test(`refus ${code} (${cases.length})`, async () => {
    for (const mutate of cases) {
      const w = world();
      mutate(w);
      const { done, writes } = await pass(w);
      assert.ok(done[0]?.reasons.includes(code), `${code}: ${JSON.stringify(done)}`);
      assert.equal(writes.length, 0, code);
    }
  });
}

test("une demande de changement levée ne bloque plus", async () => {
  const w = world();
  w.reviews = [review(1, "CHANGES_REQUESTED"), review(2, "APPROVED")];
  assert.equal((await pass(w)).done[0].decision, "merged");
});
test("hors candidats : autre auteur, brouillon, autre branche", async () => {
  for (const mutate of [(w) => { w.pull.user.login = "SmadjaPaul"; }, (w) => { w.pull.draft = true; }, (w) => { w.pull.head.ref = "claude/x"; }]) {
    const w = world();
    mutate(w);
    const { done, writes } = await pass(w);
    assert.deepEqual([done, writes], [[], []]);
  }
});
test("changement entre la décision et le merge : aucune écriture", async () => {
  for (const [between, code] of [[(w) => { w.pull.head.sha = "b".repeat(40); }, "head_moved"],
    [(w) => { w.reviews = [review(1, "CHANGES_REQUESTED")]; }, "changes_requested"]]) {
    const { done, writes } = await pass(world(), { between });
    assert.deepEqual([done[0].reasons, writes.length], [[code], 0]);
  }
});
test("GitHub refuse le merge (409 tête déplacée, 405 règle) : erreur, pas de second essai", async () => {
  for (const status of [409, 405]) {
    const w = world();
    w.mergeStatus = status;
    const { done, writes } = await pass(w);
    assert.deepEqual([done[0].reasons, writes.length], [[`http_${status}`], 1]);
  }
});
test("dry-run : jeton en lecture seule, aucune écriture ; désactivé : aucun appel", async () => {
  const { done, writes, grants } = await pass(world(), { mode: "dry-run" });
  assert.deepEqual([done[0].decision, writes.length, grants[0].permissions.contents], ["would_merge", 0, "read"]);
  for (const mode of [undefined, "", "true"]) {
    assert.deepEqual(await run({ mode, fetchImpl: () => assert.fail("network") }), [{ reason: "disabled" }]);
  }
});
test("autre App ou App élargie : arrêt avant tout jeton", async () => {
  await assert.rejects(pass(world(), { appId: 5928991 }), /merger_app_refused/);
  const w = world();
  w.permissions.administration = "write";
  await assert.rejects(pass(w), /merger_permissions_refused/);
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
