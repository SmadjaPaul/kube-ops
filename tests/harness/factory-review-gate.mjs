// PLT-768 : canal de confiance, hors réseau (faux GitHub, reviewer simulé).
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { gate } from "../../scripts/optio/factory-review-gate.mjs";
import { failureDetail, tokens } from "../../scripts/optio/factory-review-run.mjs";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "factory-review-gate-test-"));
after(() => fs.rmSync(tmp, { recursive: true, force: true }));
const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const HEAD = "a".repeat(40);
const BASE = "b".repeat(40);
const pull = { number: 7, state: "open", draft: false, user: { login: "author[bot]" }, head: { sha: HEAD, repo: { full_name: "o/r" } },
  base: { sha: BASE, ref: "main", repo: { default_branch: "main", full_name: "o/r" } } };

async function pass({ appId = 4242, reviewed, existing = [], attempts = [], pulls = [pull], git = () => {}, max, revision, rechecks, arrivals = {} }) {
  const writes = [];
  let reviews = 0;
  const reply = (body) => new Response(JSON.stringify(body));
  const fetchImpl = async (url, options) => {
    if (url.endsWith("/installation")) return reply({ id: 1 });
    if (url.endsWith("/access_tokens")) return reply({ token: "test-token" });
    if (options.method !== "GET") {
      writes.push(JSON.parse(options.body));
      return reply({ id: 2, app: { id: 4242, slug: "reviewer" } });
    }
    if (url.includes("/pulls?")) return reply(pulls);
    if (url.endsWith("/contents/scripts/optio/review-rechecks.json")) {
      return reply({ content: Buffer.from(JSON.stringify(rechecks ?? [])).toString("base64") });
    }
    if (url.includes("/check-suites?")) {
      const at = arrivals[url.split("/commits/")[1].slice(0, 40)];
      return reply({ check_suites: at ? [{ created_at: at }] : [] });
    }
    if (url.includes("check_name=factory-review-attempt&")) return reply({ check_runs: attempts });
    if (url.includes("check-runs?")) return reply({ check_runs: existing });
    if (url.includes("/compare/")) return reply({ merge_base_commit: { sha: BASE } });
    return reply(pull);
  };
  const review = () => { reviews += 1; return { out: reviewed }; };
  const done = await gate({ repo: "o/r", appId, pem, env: { FACTORY_REVIEW_REVISION: revision }, tmp, max, fetchImpl, git, review });
  // Les marques d'essai : leur création (name) et leur mise à jour (titre).
  const verdicts = writes.filter((write) => write.name !== "factory-review-attempt" && !write.output?.title?.startsWith("factory-review-attempt"));
  return { done, writes: verdicts, marks: writes.filter((write) => write.name === "factory-review-attempt").length, reviews, all: writes };
}

test("App interdite (Actions, Factory) : aucun appel", async () => {
  for (const appId of [15368, 5928991, 0]) await assert.rejects(pass({ appId }), /reviewer_app_refused/);
});
test("aucun verdict : aucun check factory-review, une marque d'essai", async () => {
  const { done, writes, marks } = await pass({ reviewed: { verdict: null, reason: "reviewer_failed" } });
  assert.deepEqual([writes.length, marks, done[0].conclusion], [0, 1, null]);
});
test("trois essais récents sans verdict : pause, aucune conclusion, aucune revue", async () => {
  const { done, writes, marks, reviews } = await pass({ attempts: [{}, {}, {}] });
  assert.deepEqual([done[0].reason, writes.length, marks, reviews], ["retries_paused", 0, 0, 0]);
});
test("essais de plus de 6 heures : la revue reprend sans nouveau commit", async () => {
  const old = { started_at: new Date(Date.now() - 7 * 3600_000).toISOString() };
  const { marks, reviews } = await pass({ attempts: [old, old, old], reviewed: { verdict: null, reason: "reviewer_failed" } });
  assert.deepEqual([marks, reviews], [1, 1]);
});
test("nouvelle révision du relecteur : les essais de l'ancienne ne comptent plus, la borne reste", async () => {
  const mark = (external_id) => ({ external_id, started_at: new Date().toISOString() });
  const reviewed = { verdict: null, reason: "reviewer_failed", cause: "output_truncated" };
  assert.equal((await pass({ revision: "r2", attempts: [mark(""), mark(""), mark("")], reviewed })).reviews, 1);
  const paused = await pass({ revision: "r2", attempts: [mark("r2"), mark("r2"), mark("r2")], reviewed });
  assert.deepEqual([paused.reviews, paused.done[0].reason], [0, "retries_paused"]);
});
test("échec du reviewer : codes de listes fermées seulement, écrits sur la marque d'essai", async () => {
  const end = (message) => JSON.stringify({ type: "message_end", message });
  const secret = "sk-ne-doit-pas-sortir";
  const rejected = (reason) => JSON.stringify({ type: "factory_pi_rejected", reason });
  for (const [error, stdout, stderr, cause] of [
    [{ code: 1 }, end({ stopReason: "error", errorMessage: `output_truncated: ${secret}` }), secret, "output_truncated"],
    [{ code: 1 }, end({ stopReason: "length" }), "", "output_truncated"],
    [{ code: 78 }, "", rejected("review_too_large"), "review_too_large"],
    [{ code: 1 }, end({ errorMessage: `${secret}: x` }), rejected(secret), "unknown"],
    [{ killed: true, signal: "SIGTERM" }, "", "", "timeout"],
    [{ code: "ERR_CHILD_PROCESS_STDIO_MAXBUFFER" }, "", "", "buffer_exceeded"],
  ]) {
    const detail = failureDetail(error, stdout, stderr);
    assert.equal(detail.cause, cause);
    assert.ok(!JSON.stringify(detail).includes(secret));
  }
  const cut = `${end({ stopReason: "length", usage: { output: 5 } })}\n{"type":"message_end","message":{"usa`;
  assert.deepEqual([tokens(cut).output, failureDetail({ killed: true }, cut, "").cause], [5, "timeout"]);
  const { all, done } = await pass({ reviewed: { verdict: null, reason: "reviewer_failed", cause: "quota_exhausted" } });
  assert.equal(all.at(-1).output.title, "factory-review-attempt: reviewer_failed quota_exhausted");
  assert.equal(done[0].cause, "quota_exhausted");
});
test("PR de fork ou fork supprimé : ni revue ni écriture", async () => {
  for (const repo of [{ full_name: "x/r" }, null]) {
    const { done, writes, marks, reviews } = await pass({ pulls: [{ ...pull, head: { sha: HEAD, repo } }] });
    assert.deepEqual([done.length, writes.length, marks, reviews], [0, 0, 0, 0]);
  }
});
test("une PR en erreur n'arrête pas le passage ; max borne les revues", async () => {
  let calls = 0;
  const git = () => { if (++calls === 1) throw new Error("fetch"); };
  const pulls = [pull, { ...pull, number: 8 }, { ...pull, number: 9 }];
  const { done, reviews } = await pass({ pulls, git, max: 2, reviewed: { verdict: null, reason: "reviewer_failed" } });
  assert.deepEqual([done.map((line) => line.reason), reviews], [["pull_failed", "reviewer_failed"], 1]);
  assert.equal(done[0].error, "fetch");
});
test("plusieurs bases de fusion : failure publié, et la pointe de la base est récupérée", async () => {
  const fetched = [];
  const { writes } = await pass({ reviewed: { verdict: null, reason: "ambiguous_merge_base" }, git: (_dir, _repo, refs) => fetched.push(...refs) });
  assert.equal(writes.at(-1).conclusion, "failure");
  assert.ok(fetched.some((ref) => ref.endsWith(":refs/gate/base")));
});
test("binaire : failure publié sur la tête", async () => {
  const { writes } = await pass({ reviewed: { verdict: null, reason: "binary_change" } });
  assert.deepEqual([writes[0].head_sha, writes.at(-1).conclusion], [HEAD, "failure"]);
});
test("verdict invalide : jamais success", async () => {
  fs.writeFileSync(path.join(tmp, "record-7.json"), "{}");
  const { writes } = await pass({ reviewed: { verdict: "approve", taskId: "t", envelopeSha256: "0".repeat(64), envelopeNonce: "0".repeat(32) } });
  assert.equal(writes.at(-1).conclusion, "failure");
});
test("tête déjà jugée ou brouillon : rien", async () => {
  assert.equal((await pass({ existing: [{ status: "completed" }] })).done.length, 0);
  assert.equal((await pass({ pulls: [{ ...pull, draft: true }] })).done.length, 0);
});
const refusal = (external_id) => ({ status: "completed", conclusion: "failure", external_id });
const approve = { verdict: "approve", taskId: "t", envelopeSha256: "0".repeat(64), envelopeNonce: "0".repeat(32) };
const silent = { verdict: null, reason: "reviewer_failed" };

test("refus : relu sur le même SHA seulement si la révision du relecteur change, verdict daté de la révision", async () => {
  assert.equal((await pass({ existing: [refusal("")], reviewed: silent })).reviews, 0);
  assert.equal((await pass({ revision: "r2", existing: [refusal("r2"), refusal("")], reviewed: silent })).reviews, 0);
  fs.writeFileSync(path.join(tmp, "record-7.json"), "{}");
  const { writes, reviews, all } = await pass({ revision: "r2", existing: [refusal("")], reviewed: approve });
  assert.deepEqual([reviews, writes[0].head_sha, writes[0].external_id, all[0].external_id], [1, HEAD, "r2", "r2"]);
  // Un nouveau check : aucun ancien verdict n'est réécrit.
  assert.deepEqual([writes[0].name, writes[0].status], ["factory-review", "in_progress"]);
});
test("faux positif déclaré : une relecture par entrée, liée à la PR et au SHA exacts", async () => {
  const entry = { pr: 7, head: HEAD, reason: "faux positif", evidence: "https://example.invalid/1" };
  assert.equal((await pass({ existing: [refusal("")], rechecks: [entry], reviewed: silent })).reviews, 1);
  assert.equal((await pass({ existing: [refusal("#1"), refusal("")], rechecks: [entry], reviewed: silent })).reviews, 0);
  assert.equal((await pass({ existing: [refusal("#1")], rechecks: [entry, entry], reviewed: silent })).reviews, 1);
  for (const wrong of [{ ...entry, pr: 8 }, { ...entry, head: BASE }, { ...entry, reason: "" }, { ...entry, evidence: undefined }]) {
    assert.equal((await pass({ existing: [refusal("")], rechecks: [wrong], reviewed: silent })).reviews, 0);
  }
  assert.equal((await pass({ existing: [refusal("")], rechecks: "illisible", reviewed: silent })).reviews, 0);
  assert.equal((await pass({ existing: [refusal("")], revision: "r2", rechecks: "illisible", reviewed: silent })).reviews, 0);
});
test("budget : un succès n'est jamais relu, trois verdicts et trois essais au plus, sans approbation", async () => {
  const success = { status: "completed", conclusion: "success", external_id: "r1" };
  assert.equal((await pass({ revision: "r2", existing: [success], reviewed: silent })).reviews, 0);
  const spent = await pass({ revision: "r4", existing: [refusal("r3"), refusal("r2"), refusal("r1")], reviewed: approve });
  assert.deepEqual([spent.reviews, spent.writes.length], [0, 0]);
  const old = { external_id: "r2", started_at: new Date(Date.now() - 48 * 3600_000).toISOString() };
  const paused = await pass({ revision: "r2", existing: [refusal("r1")], attempts: [old, old, old], reviewed: approve });
  assert.deepEqual([paused.reviews, paused.writes.length, paused.done[0].reason], [0, 0, "retries_paused"]);
});
test("équité : la tête qui attend depuis le plus longtemps passe d'abord, quel que soit l'ordre de GitHub", async () => {
  const at = (number, day) => ({ ...pull, number, created_at: `2026-12-0${day}T00:00:00Z` });
  const { done } = await pass({ pulls: [at(12, 7), at(11, 6), at(10, 5), at(9, 1)], reviewed: silent });
  assert.deepEqual(done.map((line) => line.pr), [9, 10, 11]);
});
test("équité : un nouveau push sur une vieille PR attend son tour", async () => {
  const at = (number, letter) => ({ ...pull, number, created_at: `2026-11-0${number}T00:00:00Z`, head: { ...pull.head, sha: letter.repeat(40) } });
  const arrivals = { ["1".repeat(40)]: "2026-12-07T12:00:00Z", ["2".repeat(40)]: "2026-12-07T10:00:00Z" };
  const { done } = await pass({ pulls: [at(1, "1"), at(2, "2")], arrivals, max: 1, reviewed: silent });
  assert.deepEqual(done.map((line) => line.pr), [2]);
});
