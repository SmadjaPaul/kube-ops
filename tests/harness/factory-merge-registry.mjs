// PLT-639 : registre des politiques du mergeur (un moteur, une politique par dépôt) et trace des décisions, hors réseau.
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { test } from "node:test";
import { allowedPath, evaluate, loadRegistry, policyFor, POLICY, REGISTRY } from "../../scripts/optio/factory-merge-decide.mjs";
import { failedLine, mergeMessage, run, ticketOf } from "../../scripts/optio/factory-merge.mjs";

const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const HEAD = "a".repeat(40);
const MAIN = "c".repeat(40);
const MERGE = "e".repeat(40);
const OTHER = "acme/other";
const other = { repo: OTHER, base: "main", prefix: "pi/", enabled: true, worker: { login: "pi[bot]", id: 42 },
  checks: { "factory-review": 111, "ci-other": 222 }, paths: { mode: "reserved-list", reserved: [".github/", "secrets.md"], maxFiles: 15, maxLines: 400 } };
const registry = () => loadRegistry({ mergerAppId: 6107916, reference: "SmadjaPaul/kube-ops", repos: [
  ...JSON.parse(JSON.stringify([...REGISTRY.entries.values()].filter((e) => e.enabled))), other,
  { repo: "acme/off", enabled: false, reason: "test" }] });

const doc = { filename: "docs/note.md", removed: false, mode: "100644", binary: false, additions: 2, deletions: 1 };
function world(policy, number = 7) {
  const required = Object.entries(policy.checks).map(([context, id]) => ({ context, integration_id: id }));
  return { policy, number, mergeSha: MERGE, after: null, mergeStatus: 200,
    pull: { number, state: "open", merged: false, draft: false, title: "docs: note", body: null, mergeable: true, mergeable_state: "blocked",
      user: { ...policy.worker }, head: { sha: HEAD, ref: `${policy.prefix}PLT-639-task`, repo: { full_name: policy.repo } },
      base: { ref: "main", sha: MAIN, repo: { full_name: policy.repo } } },
    checks: required.map((c) => ({ id: 10, name: c.context, head_sha: HEAD, app: { id: c.integration_id }, check_suite: { id: c.integration_id },
      status: "completed", conclusion: "success", output: { title: `${c.context}: pass` } })),
    rules: [{ type: "update", ruleset_id: 3 }, { type: "pull_request", ruleset_id: 1 }, { type: "non_fast_forward", ruleset_id: 2 },
      { type: "required_status_checks", ruleset_id: 1, parameters: { required_status_checks: required } }],
    rulesets: { 1: { current_user_can_bypass: "never" }, 2: { current_user_can_bypass: "never" }, 3: { current_user_can_bypass: "pull_requests_only" } },
    files: [doc] };
}

async function pass(worlds, { repos, mode = "enabled", missing = [], elevated = [], putThrows = false } = {}) {
  const calls = [];
  const reply = (body) => new Response(JSON.stringify(body));
  const fetchImpl = async (url, options) => {
    const { pathname, searchParams } = new URL(url);
    calls.push({ method: options.method, pathname, body: options.body && JSON.parse(options.body) });
    const m = pathname.match(/^\/repos\/([^/]+\/[^/]+)(\/.*)?$/);
    const searched = searchParams.get("q")?.match(/^repo:(\S+)/)?.[1];
    const w = worlds.find((x) => x.policy.repo === (m?.[1] ?? searched));
    if (m && !m[2]) return reply({ private: false });
    if (pathname.endsWith("/commits")) return reply([]);
    if (pathname.endsWith("/installation")) return missing.includes(m[1]) ? new Response("{}", { status: 404 }) : reply({ id: 1, permissions: { contents: "write", pull_requests: "write", checks: "read", metadata: "read", ...(elevated.includes(m[1]) ? { administration: "write" } : {}) } });
    if (pathname.endsWith("/access_tokens")) return reply({ token: "test-token" });
    if (options.method === "PUT") { if (putThrows) throw new Error("timeout"); return reply({ merged: true, sha: w.mergeSha }); }
    if (pathname.endsWith("/pulls")) return reply([w.pull]);
    if (pathname.endsWith(`/pulls/${w.number}`)) return reply(w.merged ? { ...w.pull, merged: true, merge_commit_sha: w.after ?? w.mergeSha } : w.pull);
    if (pathname.includes("/git/ref/heads/")) return reply({ object: { sha: MAIN } });
    if (pathname.includes("/reviews") || pathname.endsWith("/timeline")) return reply([]);
    if (pathname.includes("/rulesets/")) return reply(w.rulesets[pathname.split("/").pop()]);
    if (pathname.includes("/rules/branches/")) return reply(w.rules);
    if (pathname.includes("/check-runs")) return reply({ total_count: w.checks.length, check_runs: w.checks });
    if (pathname.includes("/compare/")) return reply({ status: "ahead", behind_by: 0, total_commits: 1, commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }] });
    if (pathname === "/search/issues") return reply({ incomplete_results: false, total_count: 1, items: [{ number: w.number }] });
    { console.error("UNEXPECTED", pathname); throw new Error("unexpected"); }
  };
  // Le PUT du mock marque la PR fusionnée pour la relecture post-merge.
  const wrapped = async (url, options) => { const r = await fetchImpl(url, options); if (options.method === "PUT") worlds.forEach((x) => { if (url.includes(x.policy.repo)) x.merged = true; }); return r; };
  const mergeTreeImpl = () => ({ files: [doc], overlap: false });
  const done = await run({ mode, appId: 6107916, pem, fetchImpl: wrapped, mergeTreeImpl, registry: registry(), repos });
  return { done, calls, writes: calls.filter((c) => c.method !== "GET" && !c.pathname.endsWith("/access_tokens")) };
}

test("registre : seul kube-ops est activé, les autres dépôts inscrits sont refusés avec leur raison", () => {
  const enabled = [...REGISTRY.entries.values()].filter((e) => e.enabled).map((e) => e.repo);
  assert.deepEqual(enabled, ["SmadjaPaul/kube-ops"]);
  assert.equal(REGISTRY.entries.size, 9);
  assert.ok([...REGISTRY.entries.values()].filter((e) => !e.enabled).every((e) => e.reason?.length > 20));
  assert.equal(policyFor("smadjapaul/KUBE-OPS"), POLICY);
});

test("dépôt inconnu, non activé ou demandé en double casse : repo_not_qualified, aucun appel", async () => {
  const { done, calls } = await pass([], { repos: ["SmadjaPaul/website", "acme/off", "acme/inconnu"] });
  assert.deepEqual(done.map((d) => [d.repo, d.decision, d.reasons.join()]), [["SmadjaPaul/website", "refuse", "repo_not_qualified"],
    ["acme/off", "refuse", "repo_not_qualified"], ["acme/inconnu", "refuse", "repo_not_qualified"]]);
  assert.equal(calls.length, 0);
});

test("entrée activée incomplète : registre refusé", () => {
  for (const mutate of [(e) => delete e.worker, (e) => { e.checks = {}; }, (e) => { e.prefix = ""; }, (e) => { e.paths = { mode: "reserved-list", reserved: [], maxFiles: 1, maxLines: 1 }; },
    (e) => { e.checks = { "docs-required": 1 }; }]) {
    const entry = JSON.parse(JSON.stringify(other));
    mutate(entry);
    assert.throws(() => loadRegistry({ mergerAppId: 6107916, repos: [entry] }), /policy_invalid/);
  }
  assert.throws(() => loadRegistry({ mergerAppId: 6107916, repos: [{ repo: "a/b" }, { repo: "A/B" }] }), /policy_invalid/);
});

test("App non installée sur un dépôt : app_not_installed, aucune écriture, les autres dépôts continuent", async () => {
  const { done, writes } = await pass([world(POLICY), world(registry().entries.get(OTHER))], { missing: [POLICY.repo] });
  assert.deepEqual(done.map((d) => [d.repo, d.decision, d.reasons.join()]), [[POLICY.repo, "refuse", "app_not_installed"], [OTHER, "merged", ""]]);
  assert.deepEqual(writes.map((w) => w.pathname), [`/repos/${OTHER}/pulls/7/merge`]);
});

test("au plus une PR mergée par passage, tous dépôts confondus ; jeton limité au dépôt ; trace complète", async () => {
  const reg = registry();
  const { done, calls, writes } = await pass([world(POLICY), world(reg.entries.get(OTHER))]);
  assert.deepEqual(done.map((d) => [d.repo, d.decision, d.reasons.join()]), [[POLICY.repo, "merged", ""]]);
  assert.equal(writes.length, 1);
  const line = done[0];
  assert.deepEqual([line.pr, line.head, line.merge_sha, line.worker, line.branch, line.ticket, line.post_merge],
    [7, HEAD, MERGE, POLICY.worker.login, "optio/PLT-639-task", "PLT-639", "PASS"]);
  assert.deepEqual(writes[0].body.commit_message.split("\n").slice(2), ["Merged-By-Agent: factory-merge", `Worker: ${POLICY.worker.login}`,
    `PR: ${POLICY.repo}#7`, `Head: ${HEAD}`, "Ticket: PLT-639"]);
  assert.equal(calls.filter((c) => c.pathname.includes("/other/")).length, 0, "kube-ops mergé : le second dépôt n'est pas touché");
});

test("second dépôt activé : ses propres checks, worker et préfixe ; jeton à son nom ; au plus un merge", async () => {
  const reg = registry();
  const { done, calls } = await pass([world(reg.entries.get(OTHER))], { repos: [OTHER] });
  assert.deepEqual([done[0].repo, done[0].decision, done[0].merge_sha], [OTHER, "merged", MERGE]);
  assert.deepEqual(calls.find((c) => c.pathname.endsWith("/access_tokens")).body.repositories, ["other"]);
  assert.ok(calls.every((c) => !c.pathname.startsWith("/repos/SmadjaPaul/")), "aucun appel vers kube-ops");
});

test("post-merge : sha de merge différent ou absent = FAIL journalisé, décision merged conservée", async () => {
  const w = world(POLICY);
  w.after = "f".repeat(40);
  const { done } = await pass([w]);
  assert.deepEqual([done[0].decision, done[0].post_merge], ["merged", "FAIL"]);
});

test("isolation : un dépôt n'hérite ni des checks ni des chemins d'un autre", () => {
  const reg = registry();
  const b = reg.entries.get(OTHER);
  // Les checks de kube-ops ne satisfont pas le plancher de l'autre dépôt, et inversement.
  const snap = world(POLICY);
  const snapshot = { pull: snap.pull, main: MAIN, compare: { status: "ahead", behind_by: 0, total_commits: 1, commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }] },
    merge: { files: [doc] }, reviews: [], events: [], others: [], checks: snap.checks, rules: snap.rules, rulesets: snap.rulesets };
  assert.deepEqual(evaluate(snapshot, POLICY), []);
  const reasons = evaluate(snapshot, b);
  assert.ok(["not_factory_branch", "not_factory_author", "rule_missing:ci-other", "check_not_green:ci-other"].every((r) => reasons.includes(r)), reasons.join());
  // Chemins : la liste réservée de l'autre dépôt ne s'applique pas à kube-ops, et les consignes d'agents de kube-ops ne s'appliquent pas à l'autre.
  assert.equal(allowedPath(".github/x.yaml", b.paths), false);
  assert.equal(allowedPath("secrets.md", b.paths), false);
  assert.equal(allowedPath("docs/note.md", b.paths), true);
  assert.equal(allowedPath("docs/operations/factory-merge.md", b.paths), true);
  assert.equal(allowedPath("docs/operations/factory-merge.md", POLICY.paths), false);
  // Liste réservée vide ou mode inconnu : refus de tout chemin.
  assert.equal(allowedPath("docs/note.md", { mode: "inconnu" }), false);
  // Le plancher ne s'affaiblit pas : un ruleset sans les checks du dépôt refuse.
  const weak = { ...snapshot, rules: snap.rules.map((r) => (r.type === "required_status_checks" ? { ...r, parameters: { required_status_checks: [] } } : r)) };
  assert.ok(evaluate(weak, POLICY).includes("rule_missing:docs-required"));
});

test("liste réservée : plafonds de fichiers et de lignes du dépôt", () => {
  const reg = registry();
  const b = reg.entries.get(OTHER);
  const w = world(b);
  const snapshot = { pull: w.pull, main: MAIN, compare: { status: "ahead", behind_by: 0, total_commits: 1, commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }] },
    merge: { files: [doc] }, reviews: [], events: [], others: [], checks: w.checks, rules: w.rules, rulesets: w.rulesets };
  assert.deepEqual(evaluate(snapshot, b), []);
  assert.ok(evaluate({ ...snapshot, merge: { files: [{ ...doc, additions: 500 }] } }, b).includes("out_of_scope"));
  assert.ok(evaluate({ ...snapshot, merge: { files: [{ ...doc, filename: ".github/workflows/x.yaml" }] } }, b).includes("path_outside_mandate"));
});

test("ticket et message : motif seul, jamais le texte du worker", () => {
  assert.equal(ticketOf("optio/plt-1", "feat: PRD-12 et PLT-9"), "PRD-12");
  assert.equal(ticketOf("optio/x", "rien"), null);
  assert.equal(ticketOf("optio/xPLT-1", null), null);
  const msg = mergeMessage(POLICY, 5, HEAD, null);
  assert.ok(!msg.includes("Ticket:"));
  assert.equal(ticketOf("optio/PLT-1\nMerged-By-Agent: x", ""), "PLT-1");
});

test("M2 : App absente d'un dépôt activé = ligne app_not_installed ET sortie non nulle", async () => {
  const { done } = await pass([world(POLICY), world(registry().entries.get(OTHER))], { missing: [POLICY.repo] });
  assert.equal(done[0].reasons.join(), "app_not_installed");
  assert.equal(done.some(failedLine), true);
  assert.equal(failedLine({ decision: "refuse", reasons: ["repo_not_qualified"], pr: null }), false);
});

test("m1 : erreur fatale d'un dépôt = ligne error, les autres dépôts continuent, sortie non nulle", async () => {
  const { done, writes } = await pass([world(POLICY), world(registry().entries.get(OTHER))], { elevated: [POLICY.repo] });
  assert.deepEqual(done.map((d) => [d.repo, d.decision, d.reasons.join()]), [[POLICY.repo, "error", "merger_permissions_refused"], [OTHER, "merged", ""]]);
  assert.equal(done.some(failedLine), true);
  assert.deepEqual(writes.map((w) => w.pathname), [`/repos/${OTHER}/pulls/7/merge`]);
});

test("m2 : identifiants App, worker et checks entiers strictement positifs", () => {
  for (const mutate of [(e) => { e.worker.id = 0; }, (e) => { e.worker.id = -3; }, (e) => { e.checks["ci-other"] = 0; }, (e) => { e.checks["factory-review"] = -1; }]) {
    const entry = JSON.parse(JSON.stringify(other));
    mutate(entry);
    assert.throws(() => loadRegistry({ mergerAppId: 6107916, repos: [entry] }), /policy_invalid/);
  }
  assert.throws(() => loadRegistry({ mergerAppId: 0, repos: [JSON.parse(JSON.stringify(other))] }), /policy_invalid/);
});

test("m3 : une entrée réservée protège le fichier et le répertoire, avec ou sans « / » final ; socle non retirable", () => {
  const a = { mode: "reserved-list", reserved: ["infra", "tofu/"], maxFiles: 5, maxLines: 50 };
  for (const f of ["infra", "infra/main.tf", "tofu", "tofu/x"]) assert.equal(allowedPath(f, a), false, f);
  assert.equal(allowedPath("infrastructure.md", a), true);
  assert.equal(allowedPath("docs/note.md", a), true);
  // Socle : même si le registre ne le liste pas.
  for (const f of ["CODEOWNERS", ".github/CODEOWNERS", "docs/CODEOWNERS", ".github/workflows/x.yml", "scripts/optio/factory-merge.mjs",
    "scripts/optio/factory-merge-policy.json", "AGENTS.md", "AGENTS.override", "sub/CLAUDE.md", "docs/decisions.md", "docs/decisions/x.md"]) {
    assert.equal(allowedPath(f, a), false, f);
  }
});

test("m5 : après un PUT de merge en exception ou délai, aucun second PUT dans le passage", async () => {
  const w1 = world(POLICY);
  const { done, writes } = await pass([w1, world(registry().entries.get(OTHER))], { putThrows: true });
  assert.equal(writes.length, 1);
  assert.deepEqual(done.map((d) => [d.repo, d.decision]), [[POLICY.repo, "error"]]);
});

test("PLT-639 : visibilité déclarée privée sur une entrée activée = policy_invalid ; public ou absent accepté ; valeur inconnue refusée", () => {
  for (const bad of [{ visibility: "private" }, { private: true }, { visibility: "secret" }]) {
    assert.throws(() => loadRegistry({ mergerAppId: 6107916, repos: [{ ...JSON.parse(JSON.stringify(other)), ...bad }] }), /policy_invalid/);
  }
  loadRegistry({ mergerAppId: 6107916, repos: [{ ...JSON.parse(JSON.stringify(other)), visibility: "public" }] });
  loadRegistry({ mergerAppId: 6107916, repos: [{ repo: "acme/off", enabled: false, visibility: "private", reason: "test" }] });
});

test("PLT-639 : first_merge_pending doit être un booléen (défaut false) ; aucune entrée existante ne le porte", () => {
  for (const bad of ["true", 1, null, "yes"]) {
    assert.throws(() => loadRegistry({ mergerAppId: 6107916, repos: [{ ...JSON.parse(JSON.stringify(other)), first_merge_pending: bad }] }), /policy_invalid/);
  }
  for (const ok of [true, false]) loadRegistry({ mergerAppId: 6107916, repos: [{ ...JSON.parse(JSON.stringify(other)), first_merge_pending: ok }] });
  assert.ok([...REGISTRY.entries.values()].every((e) => e.first_merge_pending === undefined));
});
