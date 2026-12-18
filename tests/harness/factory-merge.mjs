// PLT-694 : lecture et écriture du mergeur, API GitHub simulée (aucun dépôt réel touché).
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { loadRegistry } from "../../scripts/optio/factory-merge-decide.mjs";
import { failedLine, POLICY, run } from "../../scripts/optio/factory-merge.mjs";

const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const HEAD = "a".repeat(40);
const MAIN = "c".repeat(40);
const REPO = POLICY.repo;
const doc = { filename: "docs/architecture/note.md", removed: false, mode: "100644", binary: false, additions: 2, deletions: 1 };

function world() {
  const required = Object.entries(POLICY.checks).map(([context, id]) => ({ context, integration_id: id }));
  return {
    permissions: { contents: "write", pull_requests: "write", checks: "read", metadata: "read" },
    pull: { number: 7, state: "open", merged: false, draft: false, title: "docs: note [skip ci]", body: null, changed_files: 1,
      mergeable: true, mergeable_state: "blocked", user: { ...POLICY.worker }, head: { sha: HEAD, ref: "optio/task-1", repo: { full_name: REPO } },
      base: { ref: "main", sha: MAIN, repo: { full_name: REPO } } },
    main: MAIN,
    files: [doc], // pulls/7/files : suit la base courante de la PR
    merge: { files: [doc], overlap: false }, // git merge-tree(main, tête) : contenu réellement mergé
    commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }], closed: [{ number: 7 }], queries: [] /* la PR jugée est dans la recherche */, merges: [],
    reviews: [], events: [],
    checks: required.map((c) => ({ id: 10, name: c.context, head_sha: HEAD, app: { id: c.integration_id }, check_suite: { id: c.integration_id },
      status: "completed", conclusion: "success", output: { title: `${c.context}: pass` } })),
    rules: [{ type: "update", ruleset_id: 3 }, { type: "pull_request", ruleset_id: 1 }, { type: "non_fast_forward", ruleset_id: 2 },
      { type: "required_status_checks", ruleset_id: 1, parameters: { required_status_checks: required } }],
    rulesets: { 1: { current_user_can_bypass: "never" }, 2: { current_user_can_bypass: "never" }, 3: { current_user_can_bypass: "pull_requests_only" } },
    mergeStatus: 200,
  };
}

async function pass(w, { mode = "enabled", appId = POLICY.mergerAppId, at = {}, lifts, registry } = {}) {
  const writes = [];
  const grants = [];
  let reads = 0;
  const reply = (body) => new Response(JSON.stringify(body));
  const calls = [];
  const fetchImpl = async (url, options) => {
    const { pathname, searchParams } = new URL(url);
    calls.push({ pathname, anonymous: !options.headers.authorization });
    // Visibilité : lecture anonyme ; un dépôt privé répond 404 sans identité.
    if (pathname === `/repos/${REPO}`) return w.private ? new Response("{}", { status: 404 }) : reply({ private: false });
    if (pathname.endsWith("/commits")) { const page = Number(searchParams.get("page") ?? 1); return reply((w.baseCommits ?? []).slice((page - 1) * 100, page * 100)); }
    if (pathname.endsWith("/pulls/5")) return reply(w.priorPull);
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
    if (pathname === "/search/issues") {
      w.queries.push(searchParams.get("q"));
      return reply({ total_count: w.closed.length, incomplete_results: w.partial ?? false, items: w.closed });
    }
    if (pathname.endsWith("/check-runs")) return reply({ total_count: w.total ?? w.checks.length, check_runs: w.checks });
    if (pathname.includes("/rules/branches/")) return reply(w.rules);
    if (pathname.includes("/rulesets/")) return reply(w.rulesets[pathname.split("/").pop()]);
    if (pathname.includes("/compare/")) {
      const [size, page] = [Number(searchParams.get("per_page")), Number(searchParams.get("page") ?? 1)];
      return reply({ status: "ahead", behind_by: 0, files: w.files, total_commits: w.total_commits ?? w.commits.length,
        commits: w.commits.slice((page - 1) * size, page * size) });
    }
    throw new Error(`unexpected ${pathname}`);
  };
  const mergeTreeImpl = (args) => {
    w.merges.push(args);
    if (w.merge === "broken") throw new Error("git_failed");
    return w.merge;
  };
  const done = await run({ mode, appId, pem, fetchImpl, mergeTreeImpl, lifts, registry });
  return { done, writes, grants, calls };
}

test("positif : un seul merge, SHA attendu, message fixé, jeton borné au dépôt", async () => {
  const { done, writes, grants } = await pass(world());
  assert.equal(done[0].decision, "merged", JSON.stringify(done));
  assert.deepEqual(writes, [{ method: "PUT", pathname: `/repos/${REPO}/pulls/7/merge`, body: { sha: HEAD, merge_method: "squash",
    commit_title: "docs(factory): PR #7 mergée par factory-merge (PLT-694)", commit_message: `PR #7, tête ${HEAD}.\n\nMerged-By-Agent: factory-merge\nWorker: ${POLICY.worker.login}\nPR: ${REPO}#7\nHead: ${HEAD}` } }]);
  assert.deepEqual(grants[0], { repositories: ["kube-ops"], permissions: { checks: "read", contents: "write", pull_requests: "write" } });
});
test("base changée pendant la lecture des fichiers : le contenu face à main est jugé", async () => {
  const w = world();
  w.merge = { files: [{ ...doc, filename: "AGENTS.md" }], overlap: false };
  const { done, writes } = await pass(w); // pulls/7/files montre encore la seule note
  assert.ok(done[0].reasons.includes("path_outside_mandate"));
  assert.equal(writes.length, 0);
});
test("commit de merge fabriqué (2e page), conflit, git en panne, base changée, refus sur une autre PR de la même tête : aucune écriture", async () => {
  const crafted = world();
  crafted.commits = [...Array(100).fill(crafted.commits[0]), { sha: HEAD, parents: [{ sha: MAIN }, { sha: "d".repeat(40) }] }];
  const cut = world();
  cut.total_commits = 2;
  const conflict = world();
  conflict.merge = null;
  const broken = world();
  broken.merge = "broken";
  const retargeted = world();
  retargeted.events = [{ event: "base_ref_changed" }];
  const reopened = world();
  reopened.closed = [{ number: 6 }, { number: 7 }];
  reopened.closedReviews = [{ id: 1, state: "CHANGES_REQUESTED", user: { login: "x" } }];
  const unindexed = world();
  unindexed.closed = [];
  const partial = world();
  partial.partial = true;
  for (const [w, code] of [[crafted, "merge_commit_in_branch"], [cut, "list_incomplete"], [conflict, "merge_conflict,files_missing"], [broken, "git_failed"],
    [retargeted, "base_changed"], [reopened, "changes_requested_elsewhere"], [partial, "list_incomplete"], [unindexed, "pr_not_in_search"]]) {
    const { done, writes } = await pass(w);
    assert.deepEqual([done[0].reasons.join(), writes.length], [code, 0], code);
  }
});
test("recherche : toute PR de la tête, ouverte ou fermée ; merge calculé sur les SHA épinglés du dépôt public", async () => {
  const w = world();
  await pass(w);
  assert.equal(w.queries[0], `repo:${REPO} is:pr ${HEAD}`);
  assert.deepEqual(w.merges[0], { remote: `https://github.com/${REPO}.git`, main: MAIN, head: HEAD });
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
  // m1 (PLT-639) : l'erreur d'un dépôt est journalisée en ligne `error` (au lieu de lever), toujours sans jeton ni écriture.
  const { done, writes, grants } = await pass(w);
  assert.deepEqual(done.map((d) => [d.decision, d.reasons.join()]), [["error", "merger_permissions_refused"]]);
  assert.deepEqual([writes.length, grants.length], [0, 0]);
});

// PLT-639 : disjoncteur. Le dernier merge du mergeur sur la base doit être confirmé par sa PR, sinon circuit_open.
const MERGE = "e".repeat(40);
const mergedBy = (sha) => ({ sha, commit: { message: `PR #5, tête ${HEAD}.\n\nMerged-By-Agent: factory-merge\nWorker: ${POLICY.worker.login}\nPR: ${REPO}#5\nHead: ${HEAD}` } });
const human = { sha: "f".repeat(40), commit: { message: "chore: autre commit" } };

test("disjoncteur : dernier merge non confirmé (PR non fusionnée ou autre commit) = circuit_open, aucun merge, sortie non nulle", async () => {
  for (const priorPull of [{ merged: false, merge_commit_sha: MERGE }, { merged: true, merge_commit_sha: "d".repeat(40) }]) {
    const w = world();
    Object.assign(w, { baseCommits: [human, mergedBy(MERGE)], priorPull });
    const { done, writes } = await pass(w);
    assert.deepEqual([done.map((d) => d.reasons), writes.length, failedLine(done[0])], [[["circuit_open"]], 0, true]);
  }
});
test("disjoncteur : dernier merge confirmé, ou aucun merge du mergeur, ou levée versionnée : le passage continue", async () => {
  const ok = world();
  Object.assign(ok, { baseCommits: [mergedBy(MERGE)], priorPull: { merged: true, merge_commit_sha: MERGE } });
  assert.equal((await pass(ok)).done[0].decision, "merged");
  const none = world();
  none.baseCommits = [human];
  assert.equal((await pass(none)).done[0].decision, "merged");
  const lifted = world();
  Object.assign(lifted, { baseCommits: [mergedBy(MERGE)], priorPull: { merged: false } });
  const lifts = new Set([`${REPO.toLowerCase()}@${MERGE}`]);
  assert.equal((await pass(lifted, { lifts })).done[0].decision, "merged");
});
test("dépôt privé (404 anonyme) : repo_not_qualified, aucun jeton ni autre appel, sortie non nulle", async () => {
  const w = world();
  w.private = true;
  const { done, grants, calls, writes } = await pass(w);
  assert.deepEqual(done.map((d) => d.reasons), [["repo_not_qualified", "repo_private_anonymous_read"]]);
  assert.deepEqual([calls.map((c) => c.pathname), calls[0].anonymous, grants.length, writes.length, failedLine(done[0])], [[`/repos/${REPO}`], true, 0, 0, true]);
});

test("disjoncteur : merge non confirmé enfoui sous 100 ou 500 commits sans trailer = circuit_open (pagination, 5 pages)", async () => {
  const filler = (n) => Array.from({ length: n }, (_, i) => ({ sha: i.toString(16).padStart(40, "0"), commit: { message: `chore: ${i}` } }));
  for (const depth of [100, 399]) {
    const buried = world();
    Object.assign(buried, { baseCommits: [...filler(depth), mergedBy(MERGE)], priorPull: { merged: false, merge_commit_sha: MERGE } });
    const a = await pass(buried);
    assert.deepEqual([a.done.map((d) => d.reasons), a.writes.length, failedLine(a.done[0])], [[["circuit_open"]], 0, true]);
  }
});
test("disjoncteur : 500 commits sans trailer = circuit_open, sauf first_merge_pending (fermé + ligne info)", async () => {
  const filler = Array.from({ length: 500 }, (_, i) => ({ sha: i.toString(16).padStart(40, "0"), commit: { message: `chore: ${i}` } }));
  const closed = world();
  closed.baseCommits = filler;
  const a = await pass(closed);
  assert.deepEqual([a.done.map((d) => d.reasons), a.writes.length, failedLine(a.done[0])], [[["circuit_open"]], 0, true]);
  const pending = world();
  pending.baseCommits = filler;
  const registry = loadRegistry({ ...JSON.parse(readFileSync(new URL("../../scripts/optio/factory-merge-policy.json", import.meta.url), "utf8")) });
  registry.entries.set(REPO.toLowerCase(), Object.freeze({ ...registry.entries.get(REPO.toLowerCase()), first_merge_pending: true }));
  const b = await pass(pending, { registry });
  assert.deepEqual([b.done.map((d) => d.decision), b.done[0].reasons, failedLine(b.done[0]), b.writes.length], [["info", "merged"], ["circuit_history_bounded"], false, 1]);
});
