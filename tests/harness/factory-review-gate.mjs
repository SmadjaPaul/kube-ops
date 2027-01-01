// PLT-768 : canal de confiance, hors réseau (faux GitHub, reviewer simulé).
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";
import { gate, passes, passFailed } from "../../scripts/optio/factory-review-gate.mjs";
import { failureDetail, tokens } from "../../scripts/optio/factory-review-run.mjs";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "factory-review-gate-test-"));
after(() => fs.rmSync(tmp, { recursive: true, force: true }));
const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const HEAD = "a".repeat(40);
const BASE = "b".repeat(40);
const pull = { number: 7, state: "open", draft: false, user: { login: "author[bot]" }, head: { sha: HEAD, repo: { full_name: "o/r" } },
  base: { sha: BASE, ref: "main", repo: { default_branch: "main", full_name: "o/r" } } };

const ci = (name, conclusion = "success", extra = {}) => ({ id: 10, name, status: "completed", conclusion, app: { id: 15368 }, ...extra });
const required = (...contexts) => [{ type: "deletion" }, { type: "required_status_checks",
  parameters: { required_status_checks: contexts.map((context) => ({ context, integration_id: context === "factory-review" ? 4242 : 15368 })) } }];

// `runs`, `rules` et `now` (état de la PR relu avant la dépense) : une fonction reçoit l'URL ou le numéro ; null = HTTP 403.
async function pass({ appId = 4242, reviewed, existing = [], attempts = [], pulls = [pull], git = () => {}, max, revision, rechecks, arrivals = {},
  rules = required("v1-contract", "factory-review"), runs = [ci("v1-contract")], now, floor, budget, overlapping = () => false }) {
  const writes = [];
  const requests = [];
  let reviews = 0;
  const reply = (body) => new Response(JSON.stringify(body));
  const fetchImpl = async (url, options) => {
    requests.push({ url, body: options.body && JSON.parse(options.body) });
    if (url.endsWith("/installation")) return reply({ id: 1 });
    if (url.endsWith("/access_tokens")) return reply({ token: "test-token" });
    if (options.method !== "GET") {
      writes.push(JSON.parse(options.body));
      return reply({ id: 2, app: { id: 4242, slug: "reviewer" } });
    }
    if (url.includes("/pulls?")) return reply(pulls);
    const one = /\/pulls\/(\d+)$/.exec(url);
    if (one) {
      const listed = pulls.find((item) => item.number === Number(one[1])) ?? pull;
      return reply(now ? now(listed) : listed);
    }
    if (url.includes("/rules/branches/")) return rules ? reply(rules) : new Response("{}", { status: 403 });
    if (url.includes("/check-runs?filter=latest&")) {
      const list = typeof runs === "function" ? runs(url) : runs;
      return list ? reply({ total_count: list.length, check_runs: list }) : new Response("{}", { status: 403 });
    }
    if (url.endsWith("/contents/scripts/optio/review-rechecks.json")) {
      if (rechecks === null) return new Response("{}", { status: 403 });
      return reply({ content: Buffer.from(JSON.stringify(rechecks ?? [])).toString("base64") });
    }
    if (url.includes("/check-suites?")) {
      const at = arrivals[url.split("/commits/")[1].slice(0, 40)];
      return reply({ check_suites: at ? [{ created_at: at }] : [] });
    }
    if (url.includes("check_name=factory-review-attempt&")) return reply({ check_runs: typeof attempts === "function" ? attempts(url) : attempts });
    if (url.includes("check-runs?")) return reply({ check_runs: existing });
    if (url.includes("/compare/")) return reply({ merge_base_commit: { sha: BASE } });
    return reply(pull);
  };
  const review = () => { reviews += 1; return { out: reviewed }; };
  const done = await gate({ repo: "o/r", appId, pem, env: { FACTORY_REVIEW_REVISION: revision }, tmp, max, floor, budget, fetchImpl, git, review, localKeys: [], overlapping });
  // Les marques d'essai : leur création (name) et leur mise à jour (titre).
  const verdicts = writes.filter((write) => write.name !== "factory-review-attempt" && !write.output?.title?.startsWith("factory-review-attempt"));
  return { done, writes: verdicts, marks: writes.filter((write) => write.name === "factory-review-attempt").length, reviews, all: writes, requests };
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
  const stopped = failureDetail({ code: 1 }, end({ stopReason: "length", usage: { output: 5 } }), "");
  assert.deepEqual([stopped.cause, stopped.stop, stopped.turns], ["output_truncated", "length", 1]);
  assert.equal(failureDetail({ code: 1 }, end({ stopReason: `${secret}` }), "").stop, null);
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
const ago = (minutes, cause = "quota_exhausted", external_id = "") => ({ external_id, started_at: new Date(Date.now() - minutes * 60_000).toISOString(),
  output: { title: `factory-review-attempt: reviewer_failed${cause ? ` ${cause}` : ""}` } });
const DOWN = ["quota_exhausted", "rate_limited", "model_server_error", "gateway_unreachable"];
test("fournisseur indisponible : aucun essai compté, première revue comme relecture", async () => {
  for (const cause of DOWN) {
    const attempts = [ago(31, cause), ago(40, cause), ago(50, cause)];
    assert.equal((await pass({ attempts, reviewed: silent })).reviews, 1);
    const again = attempts.map((mark) => ({ ...mark, external_id: "r2" }));
    assert.equal((await pass({ attempts: again, revision: "r2", existing: [refusal("")], reviewed: silent })).reviews, 1);
  }
  for (const cause of ["model_timeout", "output_truncated", "output_not_json", "schema_invalid_after_repair", "unknown", ""]) {
    const real = [ago(1, cause), ago(40, cause), ago(50, cause)];
    assert.deepEqual(reasons((await pass({ attempts: real, reviewed: silent })).done), ["retries_paused"]);
  }
});
test("fournisseur indisponible : le passage ne lance aucune autre revue ; un vrai essai en échec ne l'arrête pas", async () => {
  const pulls = [pull, { ...pull, number: 8 }];
  for (const [cause, count] of [...DOWN.map((down) => [down, 1]), ["model_timeout", 2], ["output_truncated", 2]]) {
    const { reviews, marks } = await pass({ pulls, reviewed: { ...silent, cause } });
    assert.deepEqual([reviews, marks], [count, count]);
  }
});
test("dernier essai sur fournisseur indisponible : pas de nouvel essai avant 30 minutes, sans prendre de place", async () => {
  for (const attempts of [[ago(29)], [ago(40, "unknown"), ago(1, "rate_limited")]]) {
    const result = await pass({ attempts, reviewed: approve });
    quiet(result);
    assert.deepEqual(reasons(result.done), ["provider_wait"]);
  }
  assert.equal((await pass({ attempts: [ago(1, "unknown"), ago(10)], reviewed: silent })).reviews, 1);
  const pulls = [pull, { ...pull, number: 8, head: { ...pull.head, sha: "c".repeat(40) } }];
  const attempts = (url) => (url.includes(HEAD) ? [ago(5)] : []);
  const { done } = await pass({ pulls, attempts, max: 1, reviewed: silent });
  assert.deepEqual([done.map((line) => line.pr), reasons(done)], [[7, 8], ["provider_wait", "reviewer_failed"]]);
});
test("refus lié au contenu : le titre du check porte sa cause", async () => {
  for (const reason of ["binary_change", "ambiguous_merge_base", "stale_merge_base"]) {
    const { writes } = await pass({ reviewed: { verdict: null, reason } });
    assert.deepEqual([writes.at(-1).conclusion, writes.at(-1).output.title], ["failure", `factory-review: ${reason}`]);
  }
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

const reasons = (done) => done.map((line) => line.reason);
const quiet = ({ reviews, marks, writes }) => assert.deepEqual([reviews, marks, writes.length], [0, 0, 0]);

test("CI rouge, en cours, absente ou d'une autre App : aucune revue, aucun essai, aucune écriture, cause codée", async () => {
  for (const [runs, reason] of [
    [[ci("v1-contract", "failure")], "checks_failed"],
    [[ci("v1-contract", "cancelled")], "checks_failed"],
    [[ci("v1-contract", null, { status: "in_progress" })], "checks_pending"],
    [[], "checks_missing"],
    [[ci("oke-baseline")], "checks_missing"],
    [[ci("v1-contract", "success", { app: { id: 1 } })], "checks_missing"],
  ]) {
    const result = await pass({ runs, reviewed: approve });
    quiet(result);
    assert.deepEqual([result.done[0].reason, result.done[0].checks, result.done[0].conclusion], [reason, ["v1-contract"], null]);
  }
});
test("CI verte, skipped ou neutral : revue ; le check le plus récent d'un même nom fait foi ; hors règles : ignoré", async () => {
  for (const conclusion of ["success", "skipped", "neutral"]) {
    assert.equal((await pass({ runs: [ci("v1-contract", conclusion)], reviewed: silent })).reviews, 1);
  }
  const rerun = [ci("v1-contract", "success", { id: 12 }), ci("v1-contract", "cancelled", { id: 11 }),
    ci("stateful-plan", "failure"), ci("semgrep", null, { status: "queued" })];
  assert.equal((await pass({ runs: rerun, reviewed: silent })).reviews, 1);
  const broken = [ci("v1-contract", "success", { id: 11 }), ci("v1-contract", "failure", { id: 12 })];
  assert.equal((await pass({ runs: broken, reviewed: silent })).reviews, 0);
});
test("aucun interblocage : les checks factory-review* requis, rouges ou absents ne comptent pas", async () => {
  const rules = required("v1-contract", "factory-review", "factory-review-attempt");
  const runs = [ci("v1-contract"), ci("factory-review", "failure", { app: { id: 4242 } })];
  assert.equal((await pass({ rules, runs, reviewed: silent })).reviews, 1);
  // Relecture d'un refus sur le même SHA (nouvelle révision ou faux positif déclaré) : toujours possible, CI verte exigée.
  const entry = { pr: 7, head: HEAD, reason: "faux positif", evidence: "https://example.invalid/1" };
  for (const asked of [{ revision: "r2" }, { rechecks: [entry] }]) {
    const again = { ...asked, rules, runs, existing: [refusal("")], reviewed: silent };
    assert.equal((await pass(again)).reviews, 1);
    quiet(await pass({ ...again, runs: [ci("v1-contract", "failure")] }));
  }
});
test("règles ou checks illisibles, ou aucune CI requise : aucune revue, cause codée", async () => {
  for (const [options, error] of [[{ rules: null }, "http_403"], [{ runs: () => null }, "http_403"],
    [{ rules: required("factory-review") }, "no_required_checks"], [{ rules: [] }, "no_required_checks"]]) {
    const result = await pass({ ...options, reviewed: approve });
    quiet(result);
    assert.deepEqual([result.done[0].reason, result.done[0].error], ["checks_unreadable", error]);
  }
});
test("une PR qui attend sa CI ne prend aucune place : les suivantes passent", async () => {
  const at = (number, letter) => ({ ...pull, number, created_at: `2026-12-0${number}T00:00:00Z`, head: { ...pull.head, sha: letter.repeat(40) } });
  const runs = (url) => [ci("v1-contract", url.includes("1".repeat(40)) ? "failure" : "success")];
  const { done, reviews } = await pass({ pulls: [at(1, "1"), at(2, "2")], runs, max: 1, reviewed: silent });
  assert.deepEqual([done.map((line) => line.pr), reasons(done), reviews], [[1, 2], ["checks_failed", "reviewer_failed"], 1]);
});
test("tête, brouillon, état ou CI changés avant la dépense : aucun essai, la place va à la suivante", async () => {
  const pulls = [pull, { ...pull, number: 8 }];
  for (const change of [{ head: { ...pull.head, sha: BASE } }, { draft: true }, { state: "closed" }]) {
    const now = (listed) => (listed.number === 7 ? { ...listed, ...change } : listed);
    const { done, marks } = await pass({ pulls, now, max: 1, reviewed: silent });
    assert.deepEqual([reasons(done), marks], [["pull_changed", "reviewer_failed"], 1]);
  }
  let reads = 0;
  const result = await pass({ runs: () => [ci("v1-contract", ++reads === 1 ? "success" : "failure")], reviewed: approve });
  quiet(result);
  assert.deepEqual(reasons(result.done), ["checks_failed"]);
});

test("git bloqué : le fetch est interrompu par son délai", async () => {
  const { fetchGit } = await import("../../scripts/optio/factory-review-gate.mjs");
  const bin = fs.mkdtempSync(path.join(tmp, "bin-"));
  fs.writeFileSync(path.join(bin, "git"), "#!/bin/sh\nexec /bin/sleep 20\n", { mode: 0o755 });
  const before = process.env.PATH;
  process.env.PATH = bin;
  try {
    assert.throws(() => fetchGit(path.join(tmp, "stuck.git"), "o/r", [HEAD], 300), /ETIMEDOUT/);
  } finally {
    process.env.PATH = before;
  }
});

// PLT-1027 : plusieurs dépôts, un seul moteur.
const FLOOR = { validate: 15368, gitleaks: 15368 };
test("dépôt sans règle serveur : le plancher du registre décide, jamais une revue avant qu'il soit vert", async () => {
  const green = [ci("validate"), ci("gitleaks")];
  assert.equal((await pass({ floor: FLOOR, rules: null, runs: green, reviewed: silent })).reviews, 1);
  for (const [runs, reason] of [[[ci("validate")], "checks_missing"], [[ci("validate"), ci("gitleaks", "failure")], "checks_failed"],
    [[ci("validate"), ci("gitleaks", "success", { app: { id: 1 } })], "checks_missing"]]) {
    const result = await pass({ floor: FLOOR, rules: null, runs, reviewed: approve });
    quiet(result);
    assert.deepEqual([result.done[0].reason, result.done[0].checks], [reason, ["gitleaks"]]);
  }
  // Plancher vide, ou réduit au check de la porte : fermé.
  for (const floor of [{}, { "factory-review": 4242 }]) {
    const result = await pass({ floor, rules: null, reviewed: approve });
    quiet(result);
    assert.equal(result.done[0].error, "no_required_checks");
  }
});
test("jeton passé à git pour un dépôt privé seulement", async () => {
  for (const [value, expected] of [[true, "test-token"], [false, undefined], [undefined, undefined]]) {
    const seen = [];
    const at = { ...pull, base: { ...pull.base, repo: { ...pull.base.repo, private: value } } };
    await pass({ pulls: [at], reviewed: silent, git: (...args) => seen.push(args[4]) });
    assert.deepEqual(seen, [expected]);
  }
});
test("fetchGit : le jeton va dans l'environnement de git, jamais dans ses arguments", async () => {
  const { fetchGit } = await import("../../scripts/optio/factory-review-gate.mjs");
  const bin = fs.mkdtempSync(path.join(tmp, "bin-"));
  const log = path.join(bin, "log");
  fs.writeFileSync(path.join(bin, "git"), `#!/bin/sh\necho "args $* env $GIT_CONFIG_VALUE_0" >> "${log}"\n`, { mode: 0o755 });
  const before = process.env.PATH;
  process.env.PATH = bin;
  try {
    fetchGit(path.join(tmp, "private.git"), "o/r", [HEAD], 5_000, "fixture-token");
    fetchGit(path.join(tmp, "public.git"), "o/r", [HEAD], 5_000);
  } finally {
    process.env.PATH = before;
  }
  const encoded = Buffer.from("x-access-token:fixture-token").toString("base64");
  const lines = fs.readFileSync(log, "utf8").trim().split("\n").filter((line) => line.includes("fetch"));
  assert.equal(lines.length, 2);
  const [args, environment] = lines[0].split(" env ");
  assert.ok(!args.includes("fixture-token") && !args.includes(encoded) && environment.includes(encoded));
  assert.ok(lines[1].endsWith(" env"));
});
const registry = { entries: new Map([["o/a", { enabled: true, protection: "rulesets" }], ["o/b", { enabled: true, protection: "none", checks: FLOOR }],
  ["o/c", { enabled: true, protection: "none" }], ["o/off", { enabled: false, protection: "none", checks: FLOOR }]]) };
const visit = (options) => passes({ registry, start: 0, tmp: fs.mkdtempSync(path.join(tmp, "passes-")), ...options });
test("plusieurs dépôts : règles serveur ou plancher selon le registre, dossiers séparés, budget commun, dépôt sur chaque ligne", async () => {
  const seen = [];
  const run = async (options) => { seen.push(options); options.budget.left -= 1; return [{ pr: 1, reason: "pass" }]; };
  const done = await visit({ repos: ["o/a", "O/B", "o/c"], run });
  assert.deepEqual(done.map((line) => line.repo), ["o/a", "O/B", "o/c"]);
  assert.deepEqual(seen.map((o) => [o.floor, o.localKeys]), [[undefined, undefined], [FLOOR, []], [{}, []]]);
  assert.equal(new Set(seen.map((o) => o.tmp)).size, 3);
  assert.ok(seen.every((o) => o.budget === seen[0].budget) && seen[0].budget.left === 0);
  assert.equal(passFailed(done), false);
});
test("budget commun épuisé ou fournisseur indisponible : aucune revue dans le dépôt suivant", async () => {
  for (const [cause, max, count] of [["model_timeout", 1, 1], ["quota_exhausted", 3, 1], ["model_timeout", 3, 2]]) {
    let reviews = 0;
    const run = async ({ budget }) => {
      const result = await pass({ budget, reviewed: { ...silent, cause } });
      reviews += result.reviews;
      return result.done;
    };
    await visit({ repos: ["o/a", "o/b"], max, run });
    assert.equal(reviews, count);
  }
});
test("dépôt hors registre ou non activé : aucun appel ; dépôt en panne : les suivants passent ; les deux rendent le passage en erreur", async () => {
  const calls = [];
  const run = async ({ repo }) => {
    calls.push(repo);
    if (repo === "o/a") throw new Error("http_404");
    if (repo === "o/b") throw new Error("texte libre à ne pas recopier");
    return [];
  };
  const done = await visit({ repos: ["x/y", "O/off", "o/a", "o/b", "o/c"], run });
  assert.deepEqual(calls, ["o/a", "o/b", "o/c"]);
  assert.deepEqual(done, [{ repo: "x/y", reason: "repo_not_qualified" }, { repo: "O/off", reason: "repo_not_qualified" }, { repo: "o/a", reason: "repo_failed", error: "http_404" },
    { repo: "o/b", reason: "repo_failed", error: "gate_failed" }]);
  for (const line of done) assert.equal(passFailed([line]), true);
});
// Trois têtes toujours prêtes dans chaque dépôt : le budget va en entier au premier servi.
const busy = async ({ budget }) => (await pass({ budget, pulls: [pull, { ...pull, number: 8 }, { ...pull, number: 9 }], reviewed: silent })).done;
test("équité entre dépôts : aucun dépôt n'est affamé par un autre toujours prêt, plafond de trois inchangé", async () => {
  const served = new Set();
  // Départ par défaut : 60 passages, une chance sur 2^59 de ne jamais servir l'un des deux.
  for (let i = 0; i < 60; i += 1) {
    const done = await visit({ repos: ["o/a", "o/b"], start: undefined, run: busy });
    const reviewed = done.filter((line) => line.reason === "reviewer_failed");
    assert.equal(reviewed.length, 3);
    served.add(reviewed[0].repo);
  }
  assert.deepEqual([...served].sort(), ["o/a", "o/b"]);
});
test("départ tournant : chaque dépôt une fois ; le dépôt non servi a sa ligne de log, sans mettre le passage en erreur", async () => {
  const order = [];
  await visit({ repos: ["o/a", "o/b", "o/c"], start: 1, run: async ({ repo }) => { order.push(repo); return []; } });
  assert.deepEqual(order, ["o/b", "o/c", "o/a"]);
  const done = await visit({ repos: ["o/a", "o/b"], start: 1, run: busy });
  assert.deepEqual(done.at(-1), { repo: "o/a", conclusion: null, reason: "repo_not_served", waiting: 3 });
  assert.equal(passFailed(done), false);
  // Aucune tête en attente : aucune ligne.
  assert.deepEqual((await pass({ budget: { left: 0 }, pulls: [] })).done, []);
});
test("un seul dépôt : règles serveur, voie locale par défaut, trois revues, aucune ligne de plus", async () => {
  const seen = [];
  const pulls = [7, 8, 9, 10].map((number) => ({ ...pull, number }));
  const run = async (options) => { seen.push({ ...options, budget: { ...options.budget } }); return (await pass({ budget: options.budget, pulls, reviewed: silent })).done; };
  const done = await passes({ repos: ["SmadjaPaul/kube-ops"], tmp: fs.mkdtempSync(path.join(tmp, "passes-")), run });
  assert.deepEqual([seen.length, seen[0].budget.left, "floor" in seen[0], "localKeys" in seen[0]], [1, 3, false, false]);
  assert.deepEqual(done.map((line) => [line.pr, line.reason]), [7, 8, 9].map((number) => [number, "reviewer_failed"]));
});
test("jeton limité au dépôt relu ; faux positifs lus dans le seul dépôt de référence ; illisibles : le log nomme le dépôt", async (t) => {
  const log = t.mock.method(console, "error", () => {});
  const { requests } = await pass({ rechecks: "illisible", reviewed: silent });
  assert.deepEqual(requests.find(({ url }) => url.endsWith("/access_tokens")).body,
    { repositories: ["r"], permissions: { checks: "write", contents: "read", pull_requests: "read" } });
  assert.deepEqual(requests.map(({ url }) => url).filter((url) => url.includes("/contents/")),
    ["https://api.github.com/repos/SmadjaPaul/kube-ops/contents/scripts/optio/review-rechecks.json"]);
  assert.deepEqual(log.mock.calls.map((call) => JSON.parse(call.arguments[0])), [{ repo: "o/r", reason: "rechecks_unreadable" }]);
});
test("déclarations refusées au jeton (403) : log, aucun refus relu même avec une nouvelle révision ; une première revue passe", async (t) => {
  const log = t.mock.method(console, "error", () => {});
  for (const revision of [undefined, "r2"]) quiet(await pass({ rechecks: null, revision, existing: [refusal("")], reviewed: approve }));
  assert.equal((await pass({ rechecks: null, reviewed: silent })).reviews, 1);
  assert.deepEqual(log.mock.calls.map((call) => JSON.parse(call.arguments[0])), Array(3).fill({ repo: "o/r", reason: "rechecks_unreadable" }));
});
test("FACTORY_REVIEW_REPO : liste à virgules, espaces, vides et doublons retirés (dépôts hors registre : aucun réseau)", () => {
  const dir = fs.mkdtempSync(path.join(tmp, "app-"));
  fs.writeFileSync(path.join(dir, "app-id"), "4242\n");
  fs.writeFileSync(path.join(dir, "private-key.pem"), pem);
  const script = fileURLToPath(new URL("../../scripts/optio/factory-review-gate.mjs", import.meta.url));
  const cli = (value) => spawnSync(process.execPath, [script], { encoding: "utf8", timeout: 30_000, env: { PATH: process.env.PATH, FACTORY_REVIEW_PUBLISH: "enabled",
    FACTORY_REVIEW_REPO: value, FACTORY_REVIEW_APP_DIR: dir, AGENTGATEWAY_URL: "http://127.0.0.1:9", AGENTGATEWAY_API_KEY: "fixture" } });
  const { status, stdout } = cli(" x/y, x/z ,,x/y,");
  assert.deepEqual([status, stdout.trim().split("\n").map((line) => JSON.parse(line)).sort((a, b) => a.repo.localeCompare(b.repo))],
    [1, [{ repo: "x/y", reason: "repo_not_qualified" }, { repo: "x/z", reason: "repo_not_qualified" }]]);
  const empty = cli(" , ");
  assert.deepEqual([empty.status, JSON.parse(empty.stderr)], [1, { error: "configuration_missing" }]);
});
