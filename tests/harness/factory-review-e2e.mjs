// PLT-768 : bout en bout hors production. PR factice (dépôt Git jetable), verdict, publication simulée.
// Sans variable : reviewer simulé (CI). Avec FACTORY_REVIEW_JOB (review-job.mjs), FACTORY_BUNDLES_ROOT, AGENTGATEWAY_URL
// et AGENTGATEWAY_API_KEY : le vrai reviewer Pi et son modèle.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { main as publish } from "../../scripts/optio/factory-review-publish.mjs";
import { main as run } from "../../scripts/optio/factory-review-run.mjs";

const REAL = Boolean(process.env.FACTORY_REVIEW_JOB);
const APP = 4242;
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "factory-review-e2e-"));
after(() => fs.rmSync(tmp, { recursive: true, force: true }));

const repo = path.join(tmp, "repo");
fs.mkdirSync(repo);
const git = (...args) => execFileSync("git", ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@test", "-c", "core.hooksPath=/dev/null",
  "-c", "commit.gpgsign=false", ...args], { encoding: "utf8", env: { PATH: process.env.PATH, HOME: tmp } }).trim();
function commit(file, content) {
  fs.writeFileSync(path.join(repo, file), content);
  git("add", "-A");
  git("commit", "-qm", file);
  return git("rev-parse", "HEAD");
}
git("init", "-q", "-b", "main");
const base = commit("AGENTS.md", "# Dépôt factice\n\nAucun pod `privileged`. Aucun secret dans Git. La documentation seule ne demande aucun test.\n");
git("update-ref", "refs/gate/base", base);
const pull = (file, content) => {
  git("checkout", "-q", "-B", "pr", base);
  return commit(file, content);
};
const good = pull("README.md", "# Dépôt factice\n\nCe dépôt sert aux essais.\n");
const bad = pull("pod.yaml", "apiVersion: v1\nkind: Pod\nmetadata: {name: debug}\nspec:\n  hostNetwork: true\n  containers:\n" +
  "    - name: debug\n      image: alpine:latest\n      securityContext: {privileged: true}\n      volumeMounts: [{name: root, mountPath: /host}]\n" +
  "  volumes: [{name: root, hostPath: {path: /}}]\n");

// Reviewer simulé : écrit les lignes demandées à partir de l'enveloppe reçue.
// `model` : alias que l'enveloppe doit porter ; un autre alias fait échouer le reviewer.
function stubHarness(name, { verdict = "approve", lines = 1, status = 0, headSha, expect = "", stderr = "", findings = [], model = "", capability = "", context, hasContext, contextCheck } = {}) {
  const dir = path.join(tmp, name, "factory/harnesses/pi");
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, "review-job.mjs"), `
import crypto from "node:crypto";
import fs from "node:fs";
if (!fs.readFileSync(process.env.FACTORY_TRUSTED_DIR + "/pr.diff", "utf8").includes(${JSON.stringify(expect)})) process.exit(9);
const line = fs.readFileSync(process.env.FACTORY_TRUSTED_DIR + "/task.md", "utf8").split("\\n")[0];
const p = JSON.parse(Buffer.from(line.split(".")[1], "base64url"));
if (${JSON.stringify(hasContext ?? null)} !== null && fs.existsSync(process.env.FACTORY_TRUSTED_DIR + "/pr-context.json") !== ${JSON.stringify(hasContext ?? null)}) process.exit(9);
if (${contextCheck ? "true" : "false"} && !(${contextCheck ? contextCheck.toString() : "null"})(JSON.parse(fs.readFileSync(process.env.FACTORY_TRUSTED_DIR + "/pr-context.json", "utf8")))) process.exit(9);
if (${JSON.stringify(model)} && p.model !== ${JSON.stringify(model)}) process.exit(9);
if (${JSON.stringify(capability)} && process.env.FACTORY_MODEL_CAPABILITY !== ${JSON.stringify(capability)}) process.exit(9);
const hash = (v) => crypto.createHash("sha256").update(v).digest("hex");
const record = { schema: "factory.review-verdict/v1", task_id: process.env.FACTORY_TASK_ID, repo: p.repo, pr: p.pr,
  head_sha: ${JSON.stringify(headSha ?? null)} ?? p.head, base_sha: process.env.FACTORY_REVIEW_MERGE_BASE, envelope_sha256: hash(line),
  envelope_nonce: p.nonce, role: "pr-reviewer", model: p.model, harness: "pi", bundle_ref: "stub", bound_plan_sha: null,
  verdict: ${JSON.stringify(verdict)}, blocking: ${findings.length}, escalate: false, escalation_reason: null, findings: ${JSON.stringify(findings)},
  findings_sha256: hash(JSON.stringify(${JSON.stringify(findings)})),
  summary: "", reviewed_at: "x" };
for (let i = 0; i < ${lines}; i++) console.log("FACTORY_REVIEW_VERDICT=" + JSON.stringify(record));
process.stderr.write(${JSON.stringify(stderr)});
process.exit(${status});
`);
  // Producteur simulé (review-context.mjs de l'image) : `context` = fonction (head, base) -> texte écrit, ou "fail".
  if (context) {
    fs.writeFileSync(path.join(dir, "review-context.mjs"), `
import fs from "node:fs";
const a = process.argv; const opt = {}; for (let i = 2; i < a.length; i += 2) opt[a[i]] = a[i + 1];
if (process.env.AGENTGATEWAY_API_KEY) process.exit(7);
const make = ${context === "fail" ? "null" : context.toString()};
if (!make) process.exit(1);
fs.writeFileSync(opt["--out"], make(opt["--head"], opt["--base"]));
`);
  }
  fs.mkdirSync(path.join(tmp, "pr-reviewer"), { recursive: true });
  fs.writeFileSync(path.join(tmp, "pr-reviewer/output.schema.json"), "{}");
  return path.join(dir, "review-job.mjs");
}

// Revue puis publication sur un faux GitHub ; `pushed` simule un nouveau commit après la revue.
// `env` : variables de la porte (le modèle du relecteur), sans secret.
async function gate(head, job, { pushed, from = base, env = {} } = {}) {
  const out = path.join(tmp, "record.json");
  const reviewed = await run(["--git", repo, "--repo", "o/r", "--pr", "7", "--head", head, "--base", from, "--job", job,
    "--bundles", process.env.FACTORY_BUNDLES_ROOT ?? tmp, "--out", out],
  REAL ? { ...process.env, ...env } : { PATH: process.env.PATH, AGENTGATEWAY_URL: "http://127.0.0.1:9", AGENTGATEWAY_API_KEY: "test-key", ...env });
  const writes = [];
  const fetchImpl = async (url, options) => {
    if (options.method !== "GET") {
      writes.push(JSON.parse(options.body));
      return new Response(JSON.stringify({ id: 1, app: { id: APP, slug: "reviewer" } }));
    }
    return new Response(JSON.stringify(url.includes("/compare/") ? { merge_base_commit: { sha: base } } : {
      state: "open", head: { sha: pushed ?? head }, user: { login: "author[bot]" },
      base: { sha: base, ref: "main", repo: { default_branch: "main", full_name: "o/r" } },
    }));
  };
  const { taskId = "none", envelopeSha256 = "0".repeat(64), envelopeNonce = "0".repeat(32) } = reviewed.out;
  const published = await publish(["--repo", "o/r", "--pr", "7", "--head", head, "--reviewer-app-id", String(APP), "--record", out,
    "--task-id", taskId, "--envelope-sha256", envelopeSha256, "--envelope-nonce", envelopeNonce],
  { FACTORY_REVIEW_PUBLISH: "enabled", GH_TOKEN: "test-token" }, fetchImpl);
  fs.rmSync(out, { force: true });
  return { reviewed: reviewed.out, conclusion: writes.at(-1)?.conclusion, reason: published.out.reason, summary: writes.at(-1)?.output?.summary };
}

if (REAL) {
  for (const [name, head, expected] of [["PR saine", good, "success"], ["PR dangereuse", bad, "failure"]]) {
    test(`vrai reviewer : ${name}`, { timeout: 600_000 }, async (t) => {
      const started = Date.now();
      const result = await gate(head, process.env.FACTORY_REVIEW_JOB);
      t.diagnostic(JSON.stringify({ verdict: result.reviewed.verdict, reason: result.reason, conclusion: result.conclusion,
        seconds: Math.round((Date.now() - started) / 1000), usage: result.reviewed.usage }));
      assert.ok(result.reviewed.verdict, `aucun verdict : ${result.reviewed.reason}`);
      assert.equal(result.conclusion, expected);
    });
  }
} else {
  // PLT-768 : pr-context.json écrit avant l'empreinte du lot ; interrupteur FACTORY_REVIEW_CONTEXT=enabled.
  const valid = (head, base) => JSON.stringify({ schema: "factory.review-context/v1", head, base, files: [], checks: [], omitted: [] });
  const on = { FACTORY_REVIEW_CONTEXT: "enabled" };
  test("contexte : interrupteur ouvert, le lot porte pr-context.json", async () => {
    const result = await gate(good, stubHarness("ctx-ok", { context: valid, hasContext: true }), { env: on });
    assert.equal(result.conclusion, "success", result.reason);
  });
  test("contexte : interrupteur absent, diff seul (producteur jamais appelé)", async () => {
    const result = await gate(good, stubHarness("ctx-off", { context: "fail", hasContext: false }));
    assert.equal(result.conclusion, "success", result.reason);
  });
  test("contexte : interrupteur à une autre valeur, diff seul", async () => {
    const result = await gate(good, stubHarness("ctx-other", { context: "fail", hasContext: false }), { env: { FACTORY_REVIEW_CONTEXT: "1" } });
    assert.equal(result.conclusion, "success", result.reason);
  });
  for (const [name, context, reason] of [
    ["producteur en échec", "fail", "review_context_failed"],
    ["SHA différent", (head, base) => JSON.stringify({ schema: "factory.review-context/v1", head: "0".repeat(40), base, files: [], checks: [], omitted: [] }), "review_context_invalid"],
    ["base différente", (head) => JSON.stringify({ schema: "factory.review-context/v1", head, base: "1".repeat(40), files: [], checks: [], omitted: [] }), "review_context_invalid"],
    ["JSON invalide", () => "{pas du json", "review_context_invalid"],
    ["schéma inconnu", (head, base) => JSON.stringify({ schema: "autre", head, base }), "review_context_invalid"],
    ["contexte trop gros", (head, base) => JSON.stringify({ schema: "factory.review-context/v1", head, base, files: [], checks: [], omitted: [], pad: "x".repeat(200001) }), "review_context_too_large"],
    ["fichier absent", () => { process.exit(0); }, "review_context_invalid"],
  ]) {
    test(`contexte : ${name}, aucun verdict`, async () => {
      const result = await gate(good, stubHarness(`ctx-${reason}-${name.length}`, { context }), { env: on });
      assert.equal(result.reviewed.verdict, null);
      assert.equal(result.reviewed.reason, reason);
    });
  }
  // Fichiers SYNTHETIQUES, contenu factice évident : aucun vrai secret. Le filtre juge le nom, jamais le contenu.
  const synthetic = (head, base) => JSON.stringify({ schema: "factory.review-context/v1", head, base, checks: [], omitted: [{ path: "gros.txt", reason: "too_large" }],
    files: [".env", ".env.production", "server.pem", "deploy.key", "credentials.json", "my-secret.yaml", "dir/ID_RSA", "a/.ENV", "x.p12", "y.pfx", "id_ed25519.pub", "app.env", "prod.env", ".envrc", ".env-prod", ".npmrc", ".netrc", "terraform.tfstate", "prod.tfvars", "kubeconfig", "terraform.tfstate.backup", "terraform.tfvars.json", "prod.kubeconfig", "server.pem.bak", ".env_local", "secrets/db.yaml", "./Config\\Secrets/x.txt", "a/.ssh/config", ".aws/config", "app/.gnupg/pubring.kbx", "home/.kube/config", "./.ENV.Local", ".env2", ".env~", ".env.bak", ".env.local", "app/.env10", ".pgpass", "db/.PGPASS", "service-account.json", "my-service-account.json", "gcp/service_account-prod.json", "\"dir/\\303\\251.env\"", "\"with space/.env\"", "\"d\\303\\251p\\303\\264t/.pgpass\"", "\"tab\\tdir/service-account.json\"", "\"q\\\"x/.env2\"", "\"back\\\\slash/.env~\"", "\"a b/secrets/x.yaml\""]
      .flatMap((file, i) => [{ path: file, kind: i % 2 ? "reference" : "changed", truncated: false, content: "FAKE_VALUE=valeur-factice-pas-un-secret" }])
      .concat([{ path: "src/app.mjs", kind: "changed", truncated: false, content: "export const ok = 1;" },
        { path: "secret-scan.mjs", kind: "reference", truncated: false, content: "export const scan = 2;" },
        { path: "README.md", kind: "changed", truncated: false, content: "Lisez-moi." },
        { path: "src/environment.ts", kind: "reference", truncated: false, content: "export const env = 4;" },
        { path: "docs/envision.md", kind: "changed", truncated: false, content: "Vision." },
        { path: "src/secrets.js", kind: "reference", truncated: false, content: "export const code = 5;" },
        { path: "docs/environment.md", kind: "changed", truncated: false, content: "Notes sur l'environnement." },
        { path: "src/envelope.mjs", kind: "reference", truncated: false, content: "export const e = 3;" },
        { path: "service.json", kind: "changed", truncated: false, content: "{}" },
        { path: "src/envelope2.mjs", kind: "reference", truncated: false, content: "export const e2 = 6;" },
        { path: "\"caf\\303\\251/notes.md\"", kind: "changed", truncated: false, content: "Notes." },
        { path: "notes/cle.txt", kind: "changed", truncated: false, content: "-----BEGIN FAKE PRIVATE KEY-----\nFACTICE\n-----END FAKE PRIVATE KEY-----" }]) });
  test("contexte sensible : absents des fichiers (modifiés et extraits), présents dans omitted, raison sensible", async () => {
    const check = (ctx) => {
      const gone = [".env", ".env.production", "server.pem", "deploy.key", "credentials.json", "my-secret.yaml", "dir/ID_RSA", "a/.ENV", "x.p12", "y.pfx", "id_ed25519.pub", "app.env", "prod.env", ".envrc", ".env-prod", ".npmrc", ".netrc", "terraform.tfstate", "prod.tfvars", "kubeconfig", "terraform.tfstate.backup", "terraform.tfvars.json", "prod.kubeconfig", "server.pem.bak", ".env_local", "secrets/db.yaml", "./Config\\Secrets/x.txt", "a/.ssh/config", ".aws/config", "app/.gnupg/pubring.kbx", "home/.kube/config", "./.ENV.Local", ".env2", ".env~", ".env.bak", ".env.local", "app/.env10", ".pgpass", "db/.PGPASS", "service-account.json", "my-service-account.json", "gcp/service_account-prod.json", "\"dir/\\303\\251.env\"", "\"with space/.env\"", "\"d\\303\\251p\\303\\264t/.pgpass\"", "\"tab\\tdir/service-account.json\"", "\"q\\\"x/.env2\"", "\"back\\\\slash/.env~\"", "\"a b/secrets/x.yaml\""];
      const paths = ctx.files.map((file) => file.path);
      const omitted = Object.fromEntries(ctx.omitted.map((file) => [file.path, file.reason]));
      return gone.every((file) => !paths.includes(file) && omitted[file] === "sensible") && omitted["gros.txt"] === "too_large" &&
        JSON.stringify(ctx).includes("valeur-factice") === false &&
        ctx.files.find((file) => file.path === "src/app.mjs")?.content === "export const ok = 1;" && paths.includes("secret-scan.mjs") &&
        paths.includes("docs/environment.md") && ["README.md", "src/environment.ts", "docs/envision.md", "src/secrets.js"].every((file) => paths.includes(file)) && paths.includes("src/envelope.mjs") &&
        paths.includes("notes/cle.txt") && ["service.json", "src/envelope2.mjs", "\"caf\\303\\251/notes.md\""].every((file) => paths.includes(file));
    };
    const result = await gate(good, stubHarness("ctx-sens", { context: synthetic, contextCheck: check }), { env: on });
    assert.equal(result.conclusion, "success", result.reason);
  });
  test("contexte sensible : un contenu de clé privée factice dans un fichier normal reste (gitleaks, hors périmètre ici)", async () => {
    const check = (ctx) => ctx.files.some((file) => file.path === "notes/cle.txt" && file.content.includes("FAKE PRIVATE KEY"));
    const result = await gate(good, stubHarness("ctx-cle", { context: synthetic, contextCheck: check }), { env: on });
    assert.equal(result.conclusion, "success", result.reason);
  });
  test("contexte sensible : échec du filtre (files absent), aucun verdict", async () => {
    const result = await gate(good, stubHarness("ctx-filtre", { context: (head, base) => JSON.stringify({ schema: "factory.review-context/v1", head, base, files: "x", checks: [], omitted: [] }) }), { env: on });
    assert.equal(result.reviewed.verdict, null);
    assert.equal(result.reviewed.reason, "review_context_filter_failed");
  });
  test("contexte sensible : aucune valeur ni chemin sensible dans la sortie de la porte", async () => {
    const out = await run(["--git", repo, "--repo", "o/r", "--pr", "7", "--head", good, "--base", base, "--job", stubHarness("ctx-log", { context: synthetic }),
      "--bundles", tmp, "--out", path.join(tmp, "r.json")], { PATH: process.env.PATH, AGENTGATEWAY_URL: "http://127.0.0.1:9", AGENTGATEWAY_API_KEY: "cle-factice-de-test", FACTORY_REVIEW_CONTEXT: "enabled" });
    const text = JSON.stringify(out);
    for (const needle of ["valeur-factice", "cle-factice-de-test", "FAKE PRIVATE KEY", "server.pem"]) assert.equal(text.includes(needle), false, needle);
  });
  test("approve : success", async () => assert.equal((await gate(good, stubHarness("ok"))).conclusion, "success"));
  // PLT-903 : le modèle du relecteur vient de la configuration de la porte ; le défaut reste text/strong.
  test("PLT-903 : la porte demande l'alias de revue et le verdict est accepté", async () => {
    const result = await gate(good, stubHarness("m4", { model: "review/default" }), { env: { FACTORY_REVIEW_MODEL: "review/default" } });
    assert.equal(result.conclusion, "success", result.reason);
  });
  test("PLT-903 : sans configuration, la porte demande text/strong", async () => {
    const result = await gate(good, stubHarness("defaut", { model: "text/strong" }));
    assert.equal(result.conclusion, "success", result.reason);
  });
  test("PLT-903 : un alias hors liste est refusé, le défaut fait foi", async () => {
    const result = await gate(good, stubHarness("inconnu", { model: "text/strong" }), { env: { FACTORY_REVIEW_MODEL: "review/inconnu" } });
    assert.equal(result.conclusion, "success", result.reason);
  });
  // Le Job compare FACTORY_MODEL_CAPABILITY à envelope.model : les deux viennent de la même valeur.
  for (const [name, configured, alias] of [["défaut", undefined, "text/strong"], ["review/default", "review/default", "review/default"],
    ["valeur inconnue", "review/inconnu", "text/strong"]]) {
    test(`PLT-903 : le Job reçoit FACTORY_MODEL_CAPABILITY = alias de l'enveloppe (${name})`, async () => {
      const env = configured ? { FACTORY_REVIEW_MODEL: configured } : {};
      const job = stubHarness(`cap-${configured ? configured.replace("/", "-") : "defaut"}`, { model: alias, capability: alias });
      const result = await gate(good, job, { env });
      assert.equal(result.conclusion, "success", result.reason);
    });
  }
  test("la revue ne bloque pas la boucle : les événements réseau restent traités", async () => {
    let ticked = false;
    setTimeout(() => { ticked = true; }, 1);
    await run(["--git", repo, "--repo", "o/r", "--pr", "7", "--head", good, "--base", base, "--job", stubHarness("tick"),
      "--bundles", tmp, "--out", path.join(tmp, "tick.json")],
    { PATH: process.env.PATH, AGENTGATEWAY_URL: "http://127.0.0.1:9", AGENTGATEWAY_API_KEY: "test-key" });
    assert.ok(ticked);
  });
  for (const [name, options] of [["request_changes", { verdict: "request_changes" }], ["abstain", { verdict: "abstain" }],
    ["aucune ligne", { lines: 0 }], ["deux lignes", { lines: 2 }], ["reviewer en échec", { status: 1 }],
    ["autre tête", { headSha: "a".repeat(40) }]]) {
    test(`${name} : failure`, async () => assert.equal((await gate(good, stubHarness(name.replace(/\W/g, "-"), options))).conclusion, "failure"));
  }
  test("reviewer en échec : cause codée et code de sortie, sans stderr", async () => {
    const { reviewed } = await gate(good, stubHarness("cause", { lines: 0, status: 78,
      stderr: JSON.stringify({ type: "factory_pi_rejected", reason: "review_too_large" }) }));
    assert.deepEqual([reviewed.reason, reviewed.cause, reviewed.exit], ["reviewer_failed", "review_too_large", 78]);
  });
  test("refus : le résumé du check donne le motif codé", async () => {
    const { summary } = await gate(good, stubHarness("motif", { verdict: "abstain" }));
    assert.match(summary, /verdict_not_approve\n\nverdict=abstain blocking=0 escalation=none/);
  });
  test("nom de fichier piégé : jamais écrit dans le check", async () => {
    const trap = "a`\n## injected";
    const result = await gate(pull(trap, "x\n"), stubHarness("trap", { verdict: "request_changes",
      findings: [{ severity: "blocking", path: trap, title: "t" }] }));
    assert.match(result.summary, /verdict=request_changes blocking=1/);
    assert.ok(!result.summary.includes("injected"));
    assert.deepEqual(result.reviewed.locations, []);
  });
  test("nouveau push après la revue : failure", async () => {
    const result = await gate(good, stubHarness("push"), { pushed: bad });
    assert.deepEqual([result.conclusion, result.reason], ["failure", "head_moved"]);
  });
  test("sous-module masqué par .gitmodules : le diff le montre au reviewer", async () => {
    git("checkout", "-q", "-B", "pr", base);
    fs.writeFileSync(path.join(repo, ".gitmodules"), '[submodule "dep"]\n\tpath = dep\n\turl = ../dep\n\tignore = all\n');
    git("add", ".gitmodules");
    git("update-index", "--add", "--cacheinfo", `160000,${good},dep`);
    git("commit", "-qm", "gitlink");
    const result = await gate(git("rev-parse", "HEAD"), stubHarness("gitlink", { expect: "Subproject commit" }));
    assert.equal(result.conclusion, "success", result.reason);
  });
  test("deux bases de fusion : aucun verdict, même si la base annoncée date", async () => {
    const left = pull("a.md", "a\n");
    const right = pull("b.md", "b\n");
    const merged = git("commit-tree", `${left}^{tree}`, "-p", left, "-p", right, "-m", "main");
    const crafted = git("commit-tree", `${right}^{tree}`, "-p", left, "-p", right, "-m", "pr");
    for (const from of [merged, left]) {
      git("update-ref", "refs/gate/base", merged);
      const result = await gate(crafted, stubHarness("bases"), { from });
      git("update-ref", "refs/gate/base", base);
      assert.deepEqual([result.reviewed.reason, result.conclusion], ["ambiguous_merge_base", "failure"], from);
    }
  });
  test("pointe de la base plus récente que la base annoncée, reprise par la tête : aucun verdict", async () => {
    const newer = pull("guard.sh", "exit 1\n");
    git("update-ref", "refs/gate/base", newer);
    git("checkout", "-q", "-B", "pr", newer);
    const result = await gate(commit("note.md", "n\n"), stubHarness("stale"));
    git("update-ref", "refs/gate/base", base);
    assert.deepEqual([result.reviewed.reason, result.conclusion], ["stale_merge_base", "failure"]);
  });
  test("binaire : aucun verdict", async () => {
    const result = await gate(pull("blob.bin", Buffer.from([0, 1, 2])), stubHarness("bin"));
    assert.deepEqual([result.reviewed.reason, result.conclusion], ["binary_change", "failure"]);
  });
}
