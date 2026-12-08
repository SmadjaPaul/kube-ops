// PLT-694 : lecture et écriture du mergeur, API GitHub simulée (aucun dépôt réel touché).
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { test } from "node:test";
import { POLICY, run } from "../../scripts/optio/factory-merge.mjs";

const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const HEAD = "a".repeat(40);
const MAIN = "c".repeat(40);
const MERGE = "e".repeat(40); // commit de test de GitHub
const REPO = POLICY.repo;
const doc = { filename: "docs/operations/note.md", status: "modified", additions: 2, deletions: 1, patch: "@@" };

function world() {
  const required = Object.entries(POLICY.checks).map(([context, id]) => ({ context, integration_id: id }));
  return {
    permissions: { contents: "write", pull_requests: "write", checks: "read", metadata: "read" },
    pull: { number: 7, state: "open", merged: false, draft: false, title: "docs: note [skip ci]", body: null, changed_files: 1, merge_commit_sha: MERGE,
      mergeable: true, mergeable_state: "blocked", user: { ...POLICY.worker }, head: { sha: HEAD, ref: "optio/task-1", repo: { full_name: REPO } },
      base: { ref: "main", sha: MAIN, repo: { full_name: REPO } } },
    main: MAIN,
    files: [doc], // pulls/7/files : suit la base courante de la PR
    compared: [doc], // compare(main...commit de test) : contenu réellement mergé
    commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }], parents: [{ sha: MAIN }, { sha: HEAD }], closed: [],
    tree: { truncated: false, tree: [{ path: doc.filename, type: "blob", mode: "100644" }] },
    reviews: [], events: [],
    checks: required.map((c) => ({ id: 10, name: c.context, head_sha: HEAD, app: { id: c.integration_id }, check_suite: { id: c.integration_id },
      status: "completed", conclusion: "success", output: { title: `${c.context}: pass` } })),
    rules: [{ type: "update", ruleset_id: 3 }, { type: "pull_request", ruleset_id: 1 }, { type: "non_fast_forward", ruleset_id: 2 },
      { type: "required_status_checks", ruleset_id: 1, parameters: { required_status_checks: required } }],
    rulesets: { 1: { current_user_can_bypass: "never" }, 2: { current_user_can_bypass: "never" }, 3: { current_user_can_bypass: "pull_requests_only" } },
    mergeStatus: 200,
  };
}

async function pass(w, { mode = "enabled", appId = POLICY.mergerAppId, at = {} } = {}) {
  const writes = [];
  const grants = [];
  let reads = 0;
  const reply = (body) => new Response(JSON.stringify(body));
  const fetchImpl = async (url, options) => {
    const { pathname, searchParams } = new URL(url);
    if (pathname.endsWith("/installation")) return reply({ id: 1, permissions: w.permissions });
    if (pathname.endsWith("/access_tokens")) { grants.push(JSON.parse(options.body)); return reply({ token: "test-token" }); }
    if (options.method !== "GET") {
      writes.push({ method: options.method, pathname, body: JSON.parse(options.body) });
      return w.mergeStatus === 200 ? reply({ merged: true }) : new Response("{}", { status: w.mergeStatus });
    }
    if (pathname.endsWith("/pulls")) return reply([w.pull]);
    if (pathname.endsWith("/pulls/7")) { at[++reads]?.(w); return reply(w.pull); }
    if (pathname.endsWith("/files")) return reply(w.files);
    if (pathname.endsWith("/git/ref/heads/main")) return reply({ object: { sha: w.main } });
    if (pathname.endsWith("/pulls/6/reviews")) return reply(w.closedReviews);
    if (pathname.endsWith("/reviews")) return reply(w.reviews);
    if (pathname.endsWith("/timeline")) return reply(pathname.includes("/issues/6/") ? [] : w.events);
    if (pathname === "/search/issues") return reply({ total_count: w.closed.length, incomplete_results: w.partial ?? false, items: w.closed });
    if (pathname.endsWith(`/git/commits/${MERGE}`)) return reply({ parents: w.parents });
    if (pathname.includes("/git/trees/")) return reply(w.tree);
    if (pathname.endsWith("/check-runs")) return reply({ total_count: w.total ?? w.checks.length, check_runs: w.checks });
    if (pathname.includes("/rules/branches/")) return reply(w.rules);
    if (pathname.includes("/rulesets/")) return reply(w.rulesets[pathname.split("/").pop()]);
    if (pathname.endsWith(`/compare/${MAIN}...${MERGE}`)) return reply({ status: "ahead", files: w.compared });
    if (pathname.includes("/compare/")) {
      const [size, page] = [Number(searchParams.get("per_page")), Number(searchParams.get("page") ?? 1)];
      return reply({ status: "ahead", behind_by: 0, files: w.files, total_commits: w.total_commits ?? w.commits.length,
        commits: w.commits.slice((page - 1) * size, page * size) });
    }
    throw new Error(`unexpected ${pathname}`);
  };
  const done = await run({ mode, appId, pem, fetchImpl });
  return { done, writes, grants };
}

test("positif : un seul merge, SHA attendu, message fixé, jeton borné au dépôt", async () => {
  const { done, writes, grants } = await pass(world());
  assert.equal(done[0].decision, "merged", JSON.stringify(done));
  assert.deepEqual(writes, [{ method: "PUT", pathname: `/repos/${REPO}/pulls/7/merge`, body: { sha: HEAD, merge_method: "squash",
    commit_title: "docs(factory): PR #7 mergée par factory-merge (PLT-694)", commit_message: `PR #7, tête ${HEAD}.` } }]);
  assert.deepEqual(grants[0], { repositories: ["kube-ops"], permissions: { checks: "read", contents: "write", pull_requests: "write" } });
});
test("base changée pendant la lecture des fichiers : le contenu face à main est jugé", async () => {
  const w = world();
  w.compared = [{ ...doc, filename: "k8s/applications/x/deployment.yaml" }];
  w.tree.tree.push({ path: w.compared[0].filename, type: "blob", mode: "100644" });
  const { done, writes } = await pass(w); // pulls/7/files montre encore la seule note
  assert.deepEqual([done[0].reasons, writes.length], [["path_outside_mandate"], 0]);
});
test("commit de merge fabriqué (2e page), commit de test périmé, base changée, refus sur une PR fermée : aucune écriture", async () => {
  const crafted = world();
  crafted.commits = [...Array(100).fill(crafted.commits[0]), { sha: HEAD, parents: [{ sha: MAIN }, { sha: "d".repeat(40) }] }];
  const cut = world();
  cut.total_commits = 2;
  const stale = world();
  stale.parents = [{ sha: "d".repeat(40) }, { sha: HEAD }];
  const retargeted = world();
  retargeted.events = [{ event: "base_ref_changed" }];
  const reopened = world();
  reopened.closed = [{ number: 6 }, { number: 7 }];
  reopened.closedReviews = [{ id: 1, state: "CHANGES_REQUESTED", user: { login: "x" } }];
  const partial = world();
  partial.partial = true;
  for (const [w, code] of [[crafted, "merge_commit_in_branch"], [cut, "list_incomplete"], [stale, "merge_result_unproven"],
    [retargeted, "base_changed"], [reopened, "changes_requested_elsewhere"], [partial, "list_incomplete"]]) {
    const { done, writes } = await pass(w);
    assert.deepEqual([done[0].reasons, writes.length], [[code], 0], code);
  }
});
test("changement juste avant le merge : aucune écriture", async () => {
  const cases = [
    [{ 2: (w) => { w.pull.head.sha = "b".repeat(40); } }, "head_moved"],
    [{ 2: (w) => { w.reviews = [{ id: 1, state: "CHANGES_REQUESTED", user: { login: "x" } }]; } }, "changes_requested"],
    [{ 3: (w) => { w.pull.base.ref = "decoy"; } }, "changed_before_merge"],
    [{ 3: (w) => { w.pull.base.sha = "d".repeat(40); } }, "changed_before_merge"],
    [{ 3: (w) => { w.pull.head.sha = "b".repeat(40); } }, "changed_before_merge"],
    [{ 3: (w) => { w.main = "d".repeat(40); } }, "changed_before_merge"],
  ];
  for (const [at, code] of cases) {
    const { done, writes } = await pass(world(), { at });
    assert.deepEqual([done[0].reasons, writes.length], [[code], 0], code);
  }
});
test("refus écarté par un bot (événements lus) et liste de checks tronquée : aucune écriture", async () => {
  const bot = world();
  bot.reviews = [{ id: 1, state: "DISMISSED", user: { login: "x" } }];
  bot.events = [{ event: "review_dismissed", actor: { type: "Bot" }, dismissed_review: { review_id: 1, state: "changes_requested" } }];
  const cut = world();
  cut.total = 99;
  for (const [w, code] of [[bot, "changes_requested"], [cut, "list_incomplete"]]) {
    const { done, writes } = await pass(w);
    assert.deepEqual([done[0].reasons, writes.length], [[code], 0]);
  }
});
test("hors candidats : autre auteur, brouillon, autre branche", async () => {
  for (const mutate of [(w) => { w.pull.user.login = "SmadjaPaul"; }, (w) => { w.pull.draft = true; }, (w) => { w.pull.head.ref = "claude/x"; }]) {
    const w = world();
    mutate(w);
    const { done, writes } = await pass(w);
    assert.deepEqual([done, writes], [[], []]);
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
