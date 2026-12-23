// PLT-639 (18/12/2026, décision de Paul) : extension du mergeur aux autres dépôts, hors réseau.
// Dépôt privé lu avec le jeton d'installation, App absente, chemin réservé, plancher sans ruleset, worker Claude Code.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { allowedPath, evaluate, loadRegistry, policyFor, REGISTRY, reservedBy } from "../../scripts/optio/factory-merge-decide.mjs";
import { gitEnv, mergeTree } from "../../scripts/optio/factory-merge-git.mjs";
import { run } from "../../scripts/optio/factory-merge.mjs";

const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const HEAD = "a".repeat(40);
const MAIN = "c".repeat(40);
const MERGE = "e".repeat(40);
const TOKEN = "ghs_testtoken123";
const OPTIO = { login: "homelab-optio-factory[bot]", id: 361336813 };
const CLAUDE = { login: "SmadjaPaul", id: 42036416 };
const doc = { filename: "docs/note.md", removed: false, mode: "100644", binary: false, additions: 2, deletions: 1 };

// Monde mergeable d'un dépôt du registre réel ; `private` suit la réponse de l'API, pas le registre.
function world(repo, { author = OPTIO, ref = "optio/PLT-639-task", priv = true, files = [doc] } = {}) {
  const policy = policyFor(repo);
  return { policy, number: 7, files,
    pull: { number: 7, state: "open", merged: false, draft: false, title: "docs: note", body: null, mergeable: true, mergeable_state: "clean",
      user: { ...author }, head: { sha: HEAD, ref, repo: { full_name: repo } },
      base: { ref: "main", sha: MAIN, repo: { full_name: repo, private: priv } } },
    checks: Object.entries(policy.checks).map(([name, app], i) => ({ id: 10 + i, name, head_sha: HEAD, app: { id: app }, check_suite: { id: 100 + i },
      status: "completed", conclusion: "success", output: { title: null } })) };
}

// Horloge fixe, avant la fin d'admission de SmadjaPaul.
const NOW = Date.parse("2026-12-23T00:00:00Z");
async function pass(worlds, { repos, missing = [], now = NOW } = {}) {
  const calls = [];
  const trees = [];
  const reply = (body) => new Response(JSON.stringify(body));
  const fetchImpl = async (url, options) => {
    const { pathname, searchParams } = new URL(url);
    calls.push({ method: options.method, pathname, auth: options.headers.authorization });
    const m = pathname.match(/^\/repos\/([^/]+\/[^/]+)(\/.*)?$/);
    const w = worlds.find((x) => x.policy.repo === (m?.[1] ?? searchParams.get("q")?.match(/^repo:(\S+)/)?.[1]));
    if (pathname.endsWith("/installation")) return missing.includes(m[1]) ? new Response("{}", { status: 404 }) : reply({ id: 1, permissions: { contents: "write", pull_requests: "write", checks: "read", metadata: "read" } });
    if (pathname.endsWith("/access_tokens")) return reply({ token: TOKEN });
    if (options.method === "PUT") { w.merged = true; return reply({ merged: true, sha: MERGE }); }
    if (pathname.endsWith("/pulls")) return reply([w.pull]);
    if (pathname.endsWith("/pulls/7")) return reply(w.merged ? { ...w.pull, merged: true, merge_commit_sha: MERGE } : w.pull);
    if (pathname.includes("/git/ref/heads/")) return reply({ object: { sha: MAIN } });
    if (pathname.includes("/reviews") || pathname.endsWith("/timeline") || /\/pulls\/\d+\/comments$/.test(pathname)) return reply([]);
    if (pathname.includes("/rules/") || pathname.includes("/rulesets/")) return new Response("{}", { status: 403 });
    if (pathname.includes("/check-runs")) return reply({ total_count: w.checks.length, check_runs: w.checks });
    if (pathname.includes("/compare/")) return reply({ status: "ahead", behind_by: 0, total_commits: 1, commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }] });
    if (pathname === "/search/issues") return reply({ incomplete_results: false, total_count: 1, items: [{ number: 7 }] });
    throw new Error(`unexpected ${pathname}`);
  };
  const mergeTreeImpl = (args) => { trees.push(args); return { files: worlds.find((x) => args.remote.includes(x.policy.repo)).files, overlap: false }; };
  const done = await run({ mode: "enabled", appId: 6107916, pem, fetchImpl, mergeTreeImpl, repos, clock: () => now });
  return { done, calls, trees, writes: calls.filter((c) => c.method === "PUT") };
}

test("registre : tous les dépôts activés sauf Atlas (aucun check), sans porte ni ruleset hors kube-ops", () => {
  const on = [...REGISTRY.entries.values()].filter((e) => e.enabled).map((e) => e.repo.split("/")[1]);
  assert.deepEqual(on, ["kube-ops", "agent-harness", "website", "homelab-infra", "mes-mots", "ha-config", "terraform-provider-polyfin",
    "terraform-provider-aiostreams"]);
  assert.equal(policyFor("SmadjaPaul/Atlas"), null);
  for (const e of [...REGISTRY.entries.values()].filter((x) => x.enabled && x.repo !== "SmadjaPaul/kube-ops")) {
    assert.deepEqual([e.protection, e.review, "factory-review" in e.checks], ["none", "none", false], e.repo);
    assert.deepEqual(e.workers.map((w) => [w.login, w.prefix]), [[OPTIO.login, "optio/"], [CLAUDE.login, "claude/"]], e.repo);
  }
  // kube-ops : porte et rulesets ; mêmes auteurs que les autres dépôts (22/12/2026).
  const k = policyFor("SmadjaPaul/kube-ops");
  assert.deepEqual([k.protection, k.checks["factory-review"], k.workers.map((w) => [w.login, w.prefix])],
    ["rulesets", 6102460, [[OPTIO.login, "optio/"], [CLAUDE.login, "claude/"]]]);
});

test("dépôt privé : merge-tree lu avec le jeton d'installation ; dépôt public : sans jeton ; trace et trailers", async () => {
  const { done, trees, writes } = await pass([world("SmadjaPaul/agent-harness")], { repos: ["SmadjaPaul/agent-harness"] });
  assert.deepEqual(done.map((d) => [d.repo, d.decision, d.reasons.join(), d.merge_sha, d.post_merge]),
    [["SmadjaPaul/agent-harness", "merged", "", MERGE, "PASS"]]);
  assert.deepEqual(trees.map((t) => t.token), [TOKEN, TOKEN], "deux lectures complètes, jeton à chacune");
  assert.equal(writes.length, 1);
  assert.ok(!JSON.stringify(done).includes(TOKEN), "jeton absent de la trace");
  const pub = await pass([world("SmadjaPaul/terraform-provider-polyfin", { priv: false })], { repos: ["SmadjaPaul/terraform-provider-polyfin"] });
  assert.equal(pub.done[0].decision, "merged");
  assert.ok(pub.trees.every((t) => !("token" in t)), "dépôt public : lecture anonyme");
});

test("protection none : aucune lecture de ruleset (403 sur privé gratuit) ; plancher seul exigé", async () => {
  const { calls } = await pass([world("SmadjaPaul/website")], { repos: ["SmadjaPaul/website"] });
  assert.equal(calls.filter((c) => c.pathname.includes("/rules")).length, 0);
  const w = world("SmadjaPaul/mes-mots");
  w.checks = w.checks.filter((c) => c.name !== "browser");
  const { done, writes } = await pass([w], { repos: ["SmadjaPaul/mes-mots"] });
  assert.deepEqual([done[0].decision, done[0].reasons], ["refuse", ["check_not_green:browser"]]);
  assert.equal(writes.length, 0);
  // Un check hors plancher en échec bloque aussi.
  const red = world("SmadjaPaul/homelab-infra");
  red.checks.push({ id: 99, name: "check", head_sha: HEAD, app: { id: 15368 }, check_suite: { id: 999 }, status: "completed", conclusion: "failure" });
  assert.deepEqual((await pass([red], { repos: ["SmadjaPaul/homelab-infra"] })).done[0].reasons, ["check_failed_or_pending"]);
});

test("App absente d'un dépôt activé : app_not_installed, aucune écriture, les autres dépôts continuent", async () => {
  const { done, writes } = await pass([world("SmadjaPaul/website"), world("SmadjaPaul/ha-config")],
    { repos: ["SmadjaPaul/website", "SmadjaPaul/ha-config"], missing: ["SmadjaPaul/website"] });
  assert.deepEqual(done.map((d) => [d.repo, d.decision, d.reasons.join()]),
    [["SmadjaPaul/website", "refuse", "app_not_installed"], ["SmadjaPaul/ha-config", "merged", ""]]);
  assert.deepEqual(writes.map((w) => w.pathname), ["/repos/SmadjaPaul/ha-config/pulls/7/merge"]);
});

test("chemins réservés du dépôt : refus path_outside_mandate ; policy-check rouge d'agent-harness : refus", async () => {
  const harness = policyFor("SmadjaPaul/agent-harness").paths;
  for (const f of ["plugins/harness-core/hooks/secret-output-guard.py", "plugins/x/hooks/a.sh", "policy.yml", "scripts/policy_check.py",
    "renovate.json5", "factory/contracts/a.json", "factory/harnesses/pi/role-envelope.mjs", "plugins/harness-core/bin/mcp-secret.py",
    "factory/role-release.json", "factory/scripts/measure-review.sh", "factory/scripts/review-eval.mjs",
    "agents/eval/skillopt/loop.py", "agents/eval/corpus/alerts.json", "evals/scenarios/friction-add.json", "evals/run.py",
    "plugins/harness-core/agents/a/b/reviewer.md", "factory/harnesses/pi/verification-result.mjs",
    "scripts/run-all-tests.sh", "scripts/test_sandbox.py", "plugins/harness-core/agents/reviewer.md", "plugins/factory-worker/agents/reviewer.md", "verify.yaml",
    "plugins/harness-core/bin/verify", "plugins/harness-core/bin/verify-hook", "plugins/harness-core/scripts/verify_hook.py",
    "scripts/verify_affected_tests.py", "tests/test_verify.py", "tests/test_verify_hook.py",
    "scripts/verify_adoption.py", "tests/test_skillopt_loop.py", "tests/test_verify_adoption.py", "tests/test_budget.py",
    "tests/budget.test.sh", "tests/test_evals_runner.py", "tests/evals-runner.test.sh", "tests/git-guard.test.sh",
    "tests/secret-output-guard.test.sh", "tests/test_ha_guard.py", "tests/test_policy.py", "tests/policy.test.sh",
    "tests/test_mcp_secret.py", "tests/test_optio_pod_git_guard.py", "tests/test_factory_main_guard.py",
    "factory/tests/fixtures/review-corpus.json", "factory/tests/guard-parity.test.mjs",
    "factory/bench/worker-bench-corpus.json", "factory/scripts/worker-bench.mjs",
    "codex/hooks.json", "scripts/optio_pod/x.py", "scripts/factory_main_guard.py", "factory/harnesses/pi/turn-budget.mjs",
    "factory/harnesses/pi/review-verdict.mjs", "factory/harnesses/pi/review-job.mjs", "factory/harnesses/pi/review-context.mjs",
    "factory/agents/pr-reviewer/agent.yaml", "factory/agents/sre-incident-responder/evals/x.json",
    ".claude/settings.json", ".mcp.json", ".github/workflows/policy-check.yml", "AGENTS.md"]) {
    assert.equal(allowedPath(f, harness), false, f);
  }
  for (const f of ["docs/headless-profile.md", "plugins/harness-core/skills/etat/SKILL.md", "factory/harnesses/pi/other.mjs", "tests/x.sh",
    // Le joker reste dans son segment et respecte le début et la fin du nom.
    "factory/harnesses/pi/preview-job.mjs", "factory/harnesses/pi/review-job.md", "factory/harnesses/pi/review-x/a.mjs",
    "factory/agents/sre-incident-responder/agent.yaml", "factory/agents/a/b/evals.md"]) {
    assert.equal(allowedPath(f, harness), true, f);
  }
  assert.equal(allowedPath("terraform/github/kube-ops-main-ruleset.tf", policyFor("SmadjaPaul/homelab-infra").paths), false);
  // PLT-1039 : homelab-infra réserve à Paul .github/, scripts/, terraform/, tools/ et mise.* ; le reste inchangé.
  const infra = policyFor("SmadjaPaul/homelab-infra").paths;
  for (const f of [".github/workflows/x.yml", ".github/dependabot.yml", "scripts/deploy.sh", "scripts/sub/tool.py",
    "terraform/main.tf", "terraform/github/kube-ops-main-ruleset.tf", "tools/gen.rs", "tools", "mise.toml", "mise.lock", "mise.toml.bak"]) {
    assert.equal(allowedPath(f, infra), false, f);
  }
  for (const f of ["docs/note.md", "k8s/app/values.yaml", "README.md", "main.tf", "src/tools/gen.rs", "mise-en-place.md", "scripts.md"]) {
    assert.equal(allowedPath(f, infra), true, f);
  }
  assert.equal(allowedPath("apps/partner/app/page.tsx", policyFor("SmadjaPaul/website").paths), false);
  // R2 : manifestes de mes-mots réservés à la racine ET imbriqués.
  const mots = policyFor("SmadjaPaul/mes-mots").paths;
  for (const f of ["package.json", "apps/web/package.json", "package-lock.json", "a/b/package-lock.json", "wrangler.jsonc",
    "workers/api/wrangler.jsonc", "wrangler.toml", "x/wrangler.toml"]) assert.equal(allowedPath(f, mots), false, f);
  for (const f of ["package.json.md", "docs/package.md", "src/wrangler.ts"]) assert.equal(allowedPath(f, mots), true, f);
  const hook = { ...doc, filename: "plugins/harness-core/hooks/secret-output-guard.py" };
  const { done, writes } = await pass([world("SmadjaPaul/agent-harness", { files: [hook] })], { repos: ["SmadjaPaul/agent-harness"] });
  assert.deepEqual([done[0].decision, done[0].reasons.includes("path_outside_mandate")], ["refuse", true]);
  assert.equal(writes.length, 0);
  // PLT-1039 : chaque famille de chemins sensibles de homelab-infra est refusée sans accord de Paul (aucune écriture).
  for (const filename of [".github/workflows/ci.yml", "scripts/verify-main-protection.py", "terraform/main.tf", "tools/tool.py", "mise.toml"]) {
    const { done, writes: w2 } = await pass([world("SmadjaPaul/homelab-infra", { files: [{ ...doc, filename }] })], { repos: ["SmadjaPaul/homelab-infra"] });
    assert.deepEqual([done[0].decision, done[0].reasons.includes("path_outside_mandate"), w2.length], ["refuse", true, 0], filename);
  }
  // Les autres chemins de homelab-infra restent fusionnables comme avant.
  const { done: okInfra } = await pass([world("SmadjaPaul/homelab-infra")], { repos: ["SmadjaPaul/homelab-infra"] });
  assert.deepEqual([okInfra[0].decision, okInfra[0].reasons], ["merged", []]);
  // La porte du dépôt n'est jamais contournée : policy-check rouge (approbation de Paul absente) = refus.
  const w = world("SmadjaPaul/agent-harness");
  w.checks.find((c) => c.name === "policy-check").conclusion = "failure";
  assert.ok((await pass([w], { repos: ["SmadjaPaul/agent-harness"] })).done[0].reasons.includes("check_not_green:policy-check"));
});

test("jokers sans RegExp construite : `*` reste dans un segment, `**` traverse, préfixe de répertoire, casse, vide", () => {
  const yes = [["plugins/*/hooks/", "plugins/a/hooks/x.py"], ["plugins/*/hooks", "plugins/a/hooks"], ["renovate.json*", "renovate.json"],
    ["renovate.json*", "renovate.json5"], ["**/package.json", "package.json"], ["**/package.json", "a/b/c/package.json"],
    ["a/**/z", "a/z"], ["a/**/z", "a/b/c/z/d"], ["*.md", "x.md"], ["a*b*c", "abc"], ["a*b*c", "axxbyyc"], ["infra", "infra/main.tf"],
    ["/infra/", "infra"], ["**", "x"]];
  const no = [["plugins/*/hooks/", "plugins/a/b/hooks/x.py"], ["*.md", "docs/x.md"], ["renovate.json*", "x/renovate.json"],
    ["**/package.json", "package.json5"], ["a/**/z", "a/b/zz"], ["a*b*c", "acb"], ["infra", "infrastructure.md"],
    ["Infra", "infra"], ["infra", ""], ["", "infra"], ["/", "infra"], ["*", ""]];
  for (const [pattern, file] of yes) assert.equal(reservedBy(pattern, file), true, `${pattern} ${file}`);
  for (const [pattern, file] of no) assert.equal(reservedBy(pattern, file), false, `${pattern} ${file}`);
  // Casse : allowedPath compare en minuscules des deux côtés.
  assert.equal(allowedPath("Plugins/A/Hooks/x.py", { mode: "reserved-list", reserved: ["plugins/*/HOOKS/"], maxFiles: 1, maxLines: 1 }), false);
  // Pas d'explosion sur un motif à plusieurs `*` et `**` (mémoïsation, glouton linéaire).
  const long = `${"a/".repeat(40)}b`;
  const started = Date.now();
  assert.equal(reservedBy("**/a/**/a/**/a/**/c", long), false);
  assert.equal(reservedBy("*a*a*a*a*a*c", "a".repeat(5000)), false);
  assert.ok(Date.now() - started < 1000);
});

test("workers : Claude Code admis sur claude/, refusé sur optio/ ; Optio refusé sur claude/ ; inconnu écarté", async () => {
  const ok = await pass([world("SmadjaPaul/mes-mots", { author: CLAUDE, ref: "claude/prd-1-x" })], { repos: ["SmadjaPaul/mes-mots"] });
  assert.equal(ok.done[0].decision, "merged");
  const late = await pass([world("SmadjaPaul/mes-mots", { author: CLAUDE, ref: "claude/prd-1-x" })],
    { repos: ["SmadjaPaul/mes-mots"], now: Date.parse("2027-01-31T22:59:00Z") });
  assert.deepEqual([late.done[0].decision, late.done[0].reasons, late.writes.length], ["refuse", ["author_expired"], 0]);
  const policy = policyFor("SmadjaPaul/mes-mots");
  const judge = (author, ref) => {
    const w = world("SmadjaPaul/mes-mots", { author, ref });
    return evaluate({ pull: w.pull, main: MAIN, compare: { status: "ahead", behind_by: 0, total_commits: 1, commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }] },
      merge: { files: [doc] }, reviews: [], events: [], comments: [], others: [], checks: w.checks, rules: [], rulesets: {} }, policy, NOW);
  };
  assert.deepEqual(judge(CLAUDE, "optio/x"), ["not_factory_branch"]);
  assert.deepEqual(judge(OPTIO, "claude/x"), ["not_factory_branch"]);
  assert.deepEqual(judge({ login: "SmadjaPaul", id: 1 }, "claude/x"), ["not_factory_author"]);
  const stranger = await pass([world("SmadjaPaul/mes-mots", { author: { login: "renovate[bot]", id: 29139614 }, ref: "renovate/x" })], { repos: ["SmadjaPaul/mes-mots"] });
  assert.deepEqual(stranger.done, [], "PR hors workers : écartée sans jugement");
});

test("registre : porte ou ruleset abandonnés seulement explicitement ; plancher non vide", () => {
  const base = { repo: "acme/x", base: "main", enabled: true, protection: "none", review: "none",
    workers: [{ login: "w[bot]", id: 1, prefix: "w/" }], checks: { ci: 2 }, paths: { mode: "reserved-list", reserved: [], maxFiles: 5, maxLines: 50 } };
  assert.doesNotThrow(() => loadRegistry({ mergerAppId: 6107916, repos: [base] }));
  for (const mutate of [(e) => { delete e.review; }, (e) => { e.checks = {}; }, (e) => { e.protection = "aucune"; }, (e) => { e.workers = []; },
    (e) => { e.workers[0].prefix = ""; }, (e) => { e.workers[0].prefix = "w"; }, (e) => { e.checks["factory-review"] = 3; }, (e) => { e.paths.reserved = ["**"]; },
    (e) => { e.paths.reserved = "x"; }]) {
    const entry = JSON.parse(JSON.stringify(base));
    mutate(entry);
    assert.throws(() => loadRegistry({ mergerAppId: 6107916, repos: [entry] }), /policy_invalid/, String(mutate));
  }
});

test("git : jeton en en-tête limité à github.com, hors argv, sans redirection ; lecture réelle intacte avec jeton", () => {
  const anon = gitEnv("/h");
  assert.equal(anon.GIT_CONFIG_COUNT, undefined);
  const env = gitEnv("/h", TOKEN);
  assert.equal(env.GIT_CONFIG_KEY_0, "http.https://github.com/.extraheader");
  assert.equal(env.GIT_CONFIG_VALUE_0, `AUTHORIZATION: basic ${Buffer.from(`x-access-token:${TOKEN}`).toString("base64")}`);
  assert.deepEqual([env.GIT_CONFIG_KEY_1, env.GIT_CONFIG_VALUE_1], ["http.followRedirects", "false"]);
  assert.throws(() => gitEnv("/h", "a b\nX: y"), /token_invalid/);
  // Dépôt local : la configuration par l'environnement ne casse pas le calcul.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "fm-all-"));
  try {
    const g = (...a) => execFileSync("git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", ...a], { encoding: "utf8" }).trim();
    g("init", "-q", "-b", "main");
    fs.writeFileSync(path.join(dir, "a.md"), "a\n");
    g("add", "."); g("commit", "-qm", "a");
    const main = g("rev-parse", "HEAD");
    fs.writeFileSync(path.join(dir, "b.md"), "b\n");
    g("add", "."); g("commit", "-qm", "b");
    const head = g("rev-parse", "HEAD");
    const out = mergeTree({ remote: `file://${dir}`, main, head, token: TOKEN });
    assert.deepEqual(out.files.map((f) => f.filename), ["b.md"]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
