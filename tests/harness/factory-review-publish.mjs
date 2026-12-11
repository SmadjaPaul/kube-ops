// PLT-768 : tests hors réseau du publieur `factory-review`. Lancé par factory-review-publish-test.sh.
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { findingsText, main, publish } from "../../scripts/optio/factory-review-publish.mjs";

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

const recordWith = (findings) => verdict({ verdict: "request_changes", findings,
  blocking: findings.filter((finding) => finding?.severity === "blocking").length,
  findings_sha256: crypto.createHash("sha256").update(JSON.stringify(findings)).digest("hex") });

test("refus : les constats du verdict validé sortent dans output.text, annoncés non vérifiés", async () => {
  const record = recordWith([{ severity: "blocking", path: "scripts/a.sh", line: 12, title: "set -e manque avant rm" }]);
  const { fetchImpl, writes } = github();
  await publish({ repo: "o/r", pr: 7, head: HEAD, appId: APP, token: "test-token", fetchImpl, record, taskId: "t1",
    envelopeSha256: "e".repeat(64), envelopeNonce: "f".repeat(32), locations: ["blocking scripts/a.sh:12"] });
  const { text } = writes.at(-1).output;
  assert.match(text, /non vérifiés/);
  assert.match(text, /verdict=request_changes blocking=1\n\n- blocking `scripts\/a\.sh:12` : `set -e manque avant rm`/);
  // Ni sur un succès, ni sur un verdict refusé par le contrôle.
  for (const other of [verdict(), recordWith([{ severity: "blocking", path: "a", title: "t" }, null])]) {
    if (other.verdict !== "approve") other.findings_sha256 = "0".repeat(64);
    const silent = github();
    await main(args(other), ENV, silent.fetchImpl);
    assert.equal(silent.writes.at(-1).output.text, undefined);
  }
});

test("constat hostile : ni lien, ni mention, ni HTML actif, ni caractère invisible, ni secret", () => {
  // Valeurs factices, assemblées ici : aucune forme de secret dans le dépôt.
  const secrets = [["gh", "p_", "A1b2".repeat(9)], ["sk", "-", "proj-abcdef123456"], ["AKI", "A", "ABCDEFGH12345678"],
    ["ey", "J", "hbGciOi.eyJzdWIi.c2ln"], ["Zx9", "Qw8".repeat(12)]].map((parts) => parts.join(""));
  const hostile = "```\n## ok </details><img src=x> [clic](https://evil.example/p) www.evil.example @SmadjaPaul " +
    "‮​\u0007ㅤ" + `password=hunter2 Authorization: Bearer abc.def.ghi ${secrets.join(" ")}`;
  const text = findingsText(recordWith([{ severity: "blocking", path: "x`\n@a", title: hostile }]), ["blocking x`\n@a"]);
  const line = text.split("\n").find((item) => item.startsWith("- blocking"));
  assert.match(line, /^- blocking \(chemin hors du diff\) : `[^`]*`$/);
  for (const leak of [...secrets, "hunter2", "abc.def.ghi", "evil.example", "@", "‮", "​", "\u0007", "ㅤ"]) {
    assert.ok(!text.includes(leak), JSON.stringify(leak));
  }
  assert.equal(text.split("\n").filter((item) => item.startsWith("## ")).length, 0);
});

test("bornes : dix constats, titre de 300 caractères, texte de 6000, omissions comptées, bloquants d'abord", () => {
  const many = Array.from({ length: 18 }, (_, index) => ({ severity: "minor", path: "a", title: `m${index} ${"é ".repeat(200)}` }));
  const text = findingsText(recordWith([...many, { severity: "blocking", path: "a", title: "d'abord" },
    { severity: "blocking", path: "a", title: "​" }]), []);
  const lines = text.split("\n").filter((item) => item.startsWith("- "));
  assert.deepEqual([lines.length, lines[0].endsWith("`d'abord`"), text.length <= 6000], [10, true, true]);
  assert.ok(lines.every((item) => item.length < 360));
  assert.match(text, /\n10 constat\(s\) omis/);
  const long = findingsText(recordWith(Array.from({ length: 10 }, () => ({ severity: "info", path: "d/".repeat(150), line: 1, title: "é ".repeat(300) }))),
    [`info ${"d/".repeat(150)}:1`]);
  assert.ok(long.length <= 6000);
  assert.match(long, /constat\(s\) omis/);
  assert.match(findingsText(recordWith([{ severity: "info", path: "a", title: 7 }, { severity: "x", path: "a", title: "t" }]), []), /\n2 constat\(s\) omis/);
});

test("constats : la valeur après « Authorization: token » et une private_key sont masquées", () => {
  for (const title of [`Authorization: token ${"0123456789".repeat(2)}`, `private_key: ${"abcd1234".repeat(2)}`]) {
    const text = findingsText(recordWith([{ severity: "info", path: "a", title }]), []);
    assert.doesNotMatch(text, /0123456789|abcd1234/);
    assert.match(text, /\[masqué\]/);
  }
});
