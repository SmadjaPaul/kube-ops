// PLT-768, D-2026-12-08-02 : voie de revue locale, hors réseau. Clés jetables, créées ici et jamais écrites hors du temporaire.
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { gate } from "../../scripts/optio/factory-review-gate.mjs";
import { attest, cli, LOCAL_REVIEW_KEYS, verifies } from "../../scripts/optio/local-review.mjs";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "factory-review-local-test-"));
after(() => fs.rmSync(tmp, { recursive: true, force: true }));
const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const pair = () => {
  const { privateKey, publicKey } = crypto.generateKeyPairSync("ed25519");
  return { privateKey, spki: publicKey.export({ type: "spki", format: "der" }).toString("base64") };
};
const mac = pair();
const HEAD = "a".repeat(40);
const BASE = "b".repeat(40);
const script = (name) => fs.readFileSync(new URL(`../../scripts/optio/${name}`, import.meta.url)).toString("base64");
const pull = { number: 7, state: "open", draft: false, title: "fix: x", body: "", changed_files: 1, user: { login: "SmadjaPaul", type: "User" },
  head: { sha: HEAD, ref: "claude/x", repo: { full_name: "o/r" } }, base: { sha: BASE, ref: "main", repo: { default_branch: "main", full_name: "o/r" } } };
const file = (filename, extra = {}) => ({ filename, additions: 1, deletions: 0, patch: "+x", ...extra });
const run = (name, conclusion = "success", extra = {}) => ({ id: 1, name, status: "completed", conclusion, app: { id: 15368 }, ...extra });
const good = attest(mac.privateKey, "o/r", 7, HEAD);
const status = (description = good, extra = {}) => ({ context: "local-review", state: "success", description, ...extra });

async function pass({ statuses = [status()], files = [file("docs/a.md")], runs = [run("v1-contract")], listed = {}, now = {}, existing = [],
  stale = false, keys = [mac.spki] } = {}) {
  const writes = [];
  const calls = [];
  let reviews = 0;
  const reply = (body) => new Response(JSON.stringify(body));
  const fetchImpl = async (url, options) => {
    calls.push(url);
    if (url.endsWith("/installation")) return reply({ id: 1 });
    if (url.endsWith("/access_tokens")) return reply({ token: "test-token" });
    if (options.method !== "GET") {
      writes.push(JSON.parse(options.body));
      return reply({ id: 2 });
    }
    if (url.includes("/pulls?")) return reply([{ ...pull, ...listed }]);
    if (url.includes("/files?")) return files ? reply(files) : new Response("{}", { status: 500 });
    if (url.includes("/statuses?")) return statuses ? reply(statuses) : new Response("{}", { status: 403 });
    if (url.endsWith("/pulls/7")) return reply({ ...pull, ...listed, ...now });
    if (url.endsWith("review-rechecks.json")) return reply({ content: Buffer.from("[]").toString("base64") });
    const scope = /contents\/scripts\/optio\/(pr-[a-z-]+\.sh)$/.exec(url)?.[1];
    if (scope) return reply({ content: stale ? "" : script(scope) });
    if (url.includes("/rules/branches/")) {
      return reply([{ type: "required_status_checks", parameters: { required_status_checks:
        ["v1-contract", "factory-review", "local-review"].map((context) => ({ context })) } }]);
    }
    if (url.includes("filter=latest")) return reply({ total_count: runs.length, check_runs: runs });
    if (url.includes("/check-suites?")) return reply({ check_suites: [] });
    if (url.includes("check_name=factory-review-attempt&")) return reply({ check_runs: [] });
    return reply({ check_runs: existing });
  };
  const review = () => { reviews += 1; return { out: { verdict: null, reason: "reviewer_failed" } }; };
  const done = await gate({ repo: "o/r", appId: 4242, pem, env: {}, tmp, fetchImpl, git: () => {}, review, localKeys: keys });
  const verdicts = writes.filter((write) => write.name === "factory-review");
  return { done, reviews, verdicts, calls, writes, why: done.find((line) => line.reason === "local_review_refused")?.why };
}
const accepted = (result) => {
  assert.deepEqual([result.reviews, result.verdicts.map((check) => [check.conclusion, check.head_sha, check.external_id])],
    [0, [["success", HEAD, "local-review"]]]);
  assert.equal(result.verdicts[0].output.title, "factory-review: local_review_accepted");
};
const refused = (result) => assert.deepEqual(result.verdicts, []);

test("voie fermée par défaut : aucune clé épinglée, aucune lecture de statut, revue ordinaire", async () => {
  assert.deepEqual(LOCAL_REVIEW_KEYS, []);
  const result = await pass({ keys: [] });
  refused(result);
  assert.deepEqual([result.reviews, result.calls.some((url) => url.includes("/statuses?"))], [1, false]);
});
test("attestation valide : success sans modèle", async () => accepted(await pass()));
test("signature mauvaise, ancienne, d'une autre PR ou d'un autre dépôt, description malformée : revue ordinaire", async () => {
  for (const description of [attest(pair().privateKey, "o/r", 7, HEAD), attest(mac.privateKey, "o/r", 7, BASE), attest(mac.privateKey, "o/r", 8, HEAD),
    attest(mac.privateKey, "o/x", 7, HEAD), good.slice(3), `${good}A`, good.replace("v1.", "v2."), `v1.${"A".repeat(86)}`, "ok", "", null]) {
    const result = await pass({ statuses: [status(description)] });
    refused(result);
    assert.equal(result.reviews, 1, String(description));
  }
  for (const statuses of [[], [status(good, { context: "local-review-2" })]]) {
    refused(await pass({ statuses }));
  }
  assert.equal(verifies(good, ["pas-une-clé"], "o/r", 7, HEAD), false);
  assert.ok(good.length <= 140);
});
test("plusieurs statuts : une signature valide suffit, un parasite plus récent ne la masque pas", async () => {
  accepted(await pass({ statuses: [status("junk"), status(good, { state: "pending" }), status()] }));
});
test("auteur App ou bot, branche de la factory, brouillon, mandat, tête déplacée : jamais admis", async () => {
  for (const [now, why] of [
    [{ user: { login: "homelab-optio-factory[bot]", type: "Bot" } }, "worker_lane"], [{ user: { login: "renovate[bot]", type: "User" } }, "worker_lane"],
    [{ user: { login: "x" } }, "worker_lane"], [{ head: { ...pull.head, ref: "optio/task-1" } }, "worker_lane"], [{ draft: true }, "draft"],
    [{ title: "MANDAT : x" }, "owner_mandate"], [{ body: "sous mandat" }, "owner_mandate"], [{ head: { ...pull.head, sha: BASE } }, "pull_changed"],
    [{ state: "closed" }, "pull_changed"], [{ base: { ...pull.base, ref: "autre" } }, "pull_changed"]]) {
    const result = await pass({ now });
    refused(result);
    assert.equal(result.why, why);
  }
  // Déjà brouillon dans la liste : ni voie locale ni modèle.
  const draft = await pass({ listed: { draft: true } });
  assert.deepEqual([draft.done.length, draft.writes.length], [0, 0]);
});
test("chemin réservé, renommage, RBAC par contenu, liste incomplète ou périmée : jamais admis", async () => {
  for (const [options, why] of [
    [{ files: [file(".github/workflows/x.yaml")] }, "scope_refused"], [{ files: [file("scripts/optio/local-review.mjs")] }, "scope_refused"],
    [{ files: [file("k8s/optional/factory-review/gate-cronjob.yaml")] }, "scope_refused"],
    [{ files: [file("docs/a.md", { previous_filename: "AGENTS.md" })] }, "scope_refused"],
    [{ files: [file("k8s/a/x.yaml", { patch: "+kind: ClusterRole" })] }, "scope_refused"],
    [{ now: { changed_files: 2 } }, "scope_refused"], [{ files: [] }, "scope_unreadable"], [{ now: { changed_files: undefined } }, "scope_unreadable"],
    [{ stale: true }, "scope_list_stale"]]) {
    const result = await pass(options);
    refused(result);
    assert.equal(result.why, why, JSON.stringify(options));
  }
  const unread = await pass({ files: null });
  refused(unread);
  assert.deepEqual([unread.done[0].reason, unread.reviews], ["local_review_unreadable", 1]);
  const forbidden = await pass({ statuses: null });
  refused(forbidden);
  assert.deepEqual([forbidden.done[0].error, forbidden.reviews], ["http_403", 1]);
});
test("check requis ou facultatif rouge ou en cours, statut non vert : jamais admis ; ceux de la porte ne comptent pas", async () => {
  for (const [options, why] of [
    [{ runs: [run("v1-contract", "failure")] }, "checks_failed"], [{ runs: [run("v1-contract", null, { status: "in_progress" })] }, "checks_pending"],
    [{ runs: [] }, "checks_missing"], [{ runs: [run("v1-contract"), run("gitleaks", "failure")] }, "checks_not_green"],
    [{ runs: [run("v1-contract"), run("semgrep", null, { status: "queued" })] }, "checks_not_green"],
    [{ statuses: [status(), { context: "autre", state: "failure" }] }, "checks_not_green"]]) {
    const result = await pass(options);
    refused(result);
    assert.equal(result.why, why);
  }
  accepted(await pass({ runs: [run("v1-contract"), run("factory-review", "failure"), run("factory-review-attempt", "neutral"),
    run("gitleaks", "failure"), run("gitleaks", "success", { id: 2 })],
  statuses: [status(), { context: "autre", state: "success" }, { context: "autre", state: "failure" }] }));
});
test("refus du modèle sur la même tête : l'attestation le dépasse par un nouveau check, un succès n'est jamais relu", async () => {
  const refusal = { status: "completed", conclusion: "failure", external_id: "" };
  for (const existing of [[refusal], [refusal, refusal, refusal]]) {
    const result = await pass({ existing });
    accepted(result);
    // Historique gardé : aucune mise à jour d'un ancien check.
    assert.equal(result.writes.length, 1);
  }
  const bad = await pass({ existing: [refusal], statuses: [status("junk")] });
  assert.deepEqual([bad.reviews, bad.writes.length], [0, 0]);
  assert.equal((await pass({ existing: [{ status: "completed", conclusion: "success" }] })).writes.length, 0);
});
test("signataire : tête propre et exacte seulement, clé jamais affichée ni écrasée", () => {
  const env = { LOCAL_REVIEW_KEY: path.join(tmp, "keys", "ed25519.pem") };
  const printed = cli(["keygen"], env);
  const spki = /^public_key=([A-Za-z0-9+/=]+)$/.exec(printed)[1];
  assert.equal(fs.statSync(env.LOCAL_REVIEW_KEY).mode & 0o777, 0o600);
  assert.throws(() => cli(["keygen"], env), /EEXIST/);
  const calls = [];
  const fake = ({ dirty = "", head = HEAD, view = {} } = {}) => (program, args) => {
    calls.push([program, ...args]);
    if (args[0] === "status") return dirty;
    if (args[0] === "rev-parse") return head;
    if (args[0] === "repo") return JSON.stringify({ nameWithOwner: "o/r", defaultBranchRef: { name: "main" } });
    if (args[0] === "pr") return JSON.stringify({ headRefOid: HEAD, state: "OPEN", isDraft: false, baseRefName: "main", ...view });
    return "";
  };
  for (const [options, code] of [[{ dirty: " M a" }, /worktree_dirty/], [{ head: BASE }, /head_mismatch/], [{ view: { isDraft: true } }, /pull_not_ready/],
    [{ view: { state: "MERGED" } }, /pull_not_ready/], [{ view: { baseRefName: "x" } }, /base_refused/]]) {
    assert.throws(() => cli(["sign", "7"], env, fake(options)), code);
  }
  assert.ok(!calls.some(([program, first]) => program === "gh" && first === "api"));
  assert.equal(cli(["sign", "7"], env, fake()), `local_review_signed repo=o/r pr=7 head=${HEAD}`);
  const post = calls.at(-1);
  assert.equal(post[2], `repos/o/r/statuses/${HEAD}`);
  assert.ok(verifies(post.at(-1).slice("description=".length), [spki], "o/r", 7, HEAD));
  fs.chmodSync(env.LOCAL_REVIEW_KEY, 0o644);
  assert.throws(() => cli(["sign", "7"], env, fake()), /key_permissions/);
  assert.throws(() => cli(["sign", "7"], { LOCAL_REVIEW_KEY: path.join(tmp, "absent") }, fake()), /key_unreadable/);
});
