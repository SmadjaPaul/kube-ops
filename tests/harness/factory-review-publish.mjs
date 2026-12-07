// PLT-768 : tests hors réseau du publieur `factory-review`. Lancé par factory-review-publish-test.sh.
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { main } from "../../scripts/optio/factory-review-publish.mjs";

const HEAD = "a".repeat(40);
const OTHER = "b".repeat(40);
const BASE = "c".repeat(40);
const APP = 4242;
const ENV = { FACTORY_REVIEW_PUBLISH: "enabled", GH_TOKEN: "test-token" };
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "factory-review-"));
after(() => fs.rmSync(dir, { recursive: true, force: true }));

const verdict = (extra = {}) => ({
  schema: "factory.review-verdict/v1", task_id: "t1", repo: "o/r", pr: 7, head_sha: HEAD, base_sha: BASE,
  envelope_sha256: "e".repeat(64), envelope_nonce: "f".repeat(32), role: "pr-reviewer", model: "text/strong", harness: "pi",
  bundle_ref: "bundle", bound_plan_sha: null, verdict: "approve", blocking: 0, escalate: false, escalation_reason: null,
  findings: [], findings_sha256: crypto.createHash("sha256").update("[]").digest("hex"), summary: "", reviewed_at: "x", ...extra,
});

function args(record) {
  const file = path.join(dir, "record.json");
  fs.rmSync(file, { force: true });
  if (record !== null) fs.writeFileSync(file, JSON.stringify(record));
  return ["--repo", "o/r", "--pr", "7", "--head", HEAD, "--reviewer-app-id", String(APP), "--record", file,
    "--task-id", "t1", "--envelope-sha256", "e".repeat(64), "--envelope-nonce", "f".repeat(32)];
}

// Faux GitHub. `compare` = null simule une lecture sans réponse.
function github({ head = HEAD, author = "homelab-optio-factory[bot]", ref = "main", compare = BASE,
  app = { id: APP, slug: "reviewer" }, patchStatus = 200 } = {}) {
  const writes = [];
  const fetchImpl = async (url, options) => {
    const json = (body, status = 200) => new Response(JSON.stringify(body), { status });
    if (options.method !== "GET") {
      writes.push(JSON.parse(options.body));
      return options.method === "POST" ? json({ id: 1, app }, 201) : json({}, patchStatus);
    }
    if (url.endsWith("/pulls/7")) {
      return json({ state: "open", head: { sha: head }, user: author && { login: author },
        base: { sha: OTHER, ref, repo: { default_branch: "main", full_name: "o/r" } } });
    }
    if (compare === null) throw new Error("timeout");
    return json({ merge_base_commit: { sha: compare } });
  };
  return { fetchImpl, writes };
}

async function expect(conclusion, reason, { record = verdict(), ...options } = {}) {
  const { fetchImpl, writes } = github(options);
  const { code, out } = await main(args(record), ENV, fetchImpl);
  assert.equal(out.reason, reason);
  assert.equal(code, conclusion === "success" ? 0 : 1);
  assert.deepEqual(writes.map((w) => [w.status, w.conclusion]), [["in_progress", undefined], ["completed", conclusion]]);
  assert.equal(writes[0].head_sha, HEAD);
}

test("verdict approve explicite sur la tête et la base exactes : success", () => expect("success", "pass"));

test("verdict non approve (équivalent neutral) : failure", async () => {
  await expect("failure", "verdict_not_approve", { record: verdict({ verdict: "abstain", escalate: true, escalation_reason: "complexe" }) });
  await expect("failure", "verdict_not_approve", { record: verdict({ verdict: "request_changes" }) });
});

test("sans verdict explicite (success PR-Agent seul compris) : failure", async () => {
  const { verdict: _, ...silent } = verdict();
  await expect("failure", "verdict_malformed", { record: silent });
  await expect("failure", "verdict_inconsistent", { record: verdict({ verdict: null }) });
  await expect("failure", "verdict_malformed", { record: null });
});

test("push après la revue : failure", () => expect("failure", "head_moved", { head: OTHER }));

test("verdict d'un SHA différent : failure", () => expect("failure", "verdict_head_mismatch", { record: verdict({ head_sha: OTHER }) }));

test("relecteur auteur de la PR, ou App Factory : failure", async () => {
  await expect("failure", "reviewer_is_author", { author: "reviewer[bot]" });
  await expect("failure", "reviewer_is_author", { app: { id: APP, slug: "homelab-optio-factory" } });
  await expect("failure", "identity_unreadable", { author: null });
});

test("base refusée, différente ou illisible : failure", async () => {
  await expect("failure", "base_refused", { ref: "release" });
  await expect("failure", "verdict_base_mismatch", { compare: OTHER });
  await expect("failure", "base_unreadable", { compare: null });
});

test("jeton d'une autre App : aucun success ; publication refusée : code 2", async () => {
  const other = github({ app: { id: 1, slug: "other" } });
  const { code, out } = await main(args(verdict()), ENV, other.fetchImpl);
  assert.deepEqual([code, out.reason, other.writes.length], [2, "publisher_identity_mismatch", 1]);
  assert.equal((await main(args(verdict()), ENV, github({ patchStatus: 403 }).fetchImpl)).out.reason, "http_403");
});

test("désactivé par défaut, App Factory ou Actions, arguments refusés : aucun appel réseau", async () => {
  const never = () => assert.fail("network call");
  const ok = args(verdict());
  assert.deepEqual(await main(ok, { GH_TOKEN: "test-token" }, never), { code: 0, out: { published: false, reason: "disabled" } });
  for (const [argv, env] of [[ok.with(7, "5928991"), ENV], [ok.with(7, "15368"), ENV], [ok.with(5, "main"), ENV],
    [ok.slice(0, 8), ENV], [ok, { FACTORY_REVIEW_PUBLISH: "enabled" }]]) {
    assert.equal((await main(argv, env, never)).code, 2);
  }
});
