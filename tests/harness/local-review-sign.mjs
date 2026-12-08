// PLT-768, D-2026-12-08-02 : signataire de la revue locale, hors réseau. Clé jetable, jamais hors du temporaire.
// git et gh sont simulés ; pr-gate.sh et sa liste réservée sont les vrais.
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { cli } from "../../scripts/optio/local-review-sign.mjs";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "local-review-sign-test-"));
after(() => fs.rmSync(tmp, { recursive: true, force: true }));
const HEAD = "a".repeat(40);
const MERGE_BASE = "c".repeat(40);
const report = (name, text) => {
  const file = path.join(tmp, name);
  fs.writeFileSync(file, text);
  return file;
};
const sign = (env, run, file = report("ok.md", `Tête : ${HEAD}\nVerdict : PASS\n`)) => cli(["sign", "7", "--review", file], env, run);

test("signataire : copie de main, tête propre et exacte, ni mandat ni chemin réservé ; clé jamais affichée ni écrasée", () => {
  const env = { LOCAL_REVIEW_KEY: path.join(tmp, "keys", "ed25519.pem") };
  const spki = /^public_key=([A-Za-z0-9+/=]+)$/.exec(cli(["keygen"], env))[1];
  assert.equal(fs.statSync(env.LOCAL_REVIEW_KEY).mode & 0o777, 0o600);
  assert.throws(() => cli(["keygen"], env), /EEXIST/);
  const calls = [];
  const fake = ({ dirty = "", head = HEAD, view = {}, files = ["docs/a.md"], stale, bases = MERGE_BASE } = {}) => (program, args) => {
    calls.push([program, ...args]);
    if (args[2] === "fetch") return "";
    if (args[2] === "rev-parse") return args[3].split("/").at(-1);
    if (args[2] === "hash-object") return path.basename(args[3]) === stale ? "other" : path.basename(args[3]);
    if (args[0] === "status") return dirty;
    if (args[0] === "fetch") return "";
    if (args[0] === "merge-base") return bases;
    if (args[0] === "rev-parse") return head;
    if (args[0] === "repo") return JSON.stringify({ nameWithOwner: "o/r" });
    if (args[1] === "--paginate") return JSON.stringify([files.map((filename) => ({ filename, additions: 1, deletions: 0, patch: "+x" }))]);
    if (args[1] === "repos/o/r/pulls/7") {
      return JSON.stringify({ state: "open", draft: false, title: "fix: x", body: null, changed_files: files.length, user: { login: "SmadjaPaul" },
        head: { sha: HEAD }, base: { ref: "main", repo: { default_branch: "main" } }, ...view });
    }
    return "";
  };
  for (const [options, code] of [[{ stale: "local-review-sign.mjs" }, /script_stale/], [{ stale: "pr-scope-check.sh" }, /script_stale/],
    [{ dirty: " M a" }, /worktree_dirty/], [{ head: "b".repeat(40) }, /head_mismatch/], [{ view: { draft: true } }, /pull_not_ready/],
    [{ view: { state: "closed" } }, /pull_not_ready/], [{ view: { base: { ref: "x", repo: { default_branch: "main" } } } }, /base_refused/],
    [{ view: { title: "MANDAT : x" } }, /owner_mandate/], [{ view: { body: "sous mandat" } }, /owner_mandate/],
    [{ files: [".github/workflows/x.yaml"] }, /scope_refused/], [{ files: ["docs/a.md", "AGENTS.md"] }, /scope_refused/], [{ bases: `${MERGE_BASE}\n${HEAD}` }, /ambiguous_merge_base/]]) {
    assert.throws(() => sign(env, fake(options)), code);
  }
  // Rapport de relecture : le SHA de tête exact et un verdict PASS, sinon rien n'est signé.
  assert.throws(() => cli(["sign", "7"], env, fake()), /usage/);
  for (const [text, code] of [[`Verdict : PASS\n${"b".repeat(40)}`, /review_head_missing/], [`${HEAD.slice(0, 12)}\nVerdict : PASS`, /review_head_missing/],
    [`${HEAD}\nVerdict : FAIL`, /review_not_passed/], [`${HEAD}\nPas de Verdict : PASS ici`, /review_not_passed/],
    [`${HEAD}\nVerdict : PASS sous réserve`, /review_not_passed/], [`${HEAD}\nVerdict : PASS\nVerdict : FAIL`, /review_not_passed/]]) {
    assert.throws(() => sign(env, fake(), report("ko.md", text)), code, text);
  }
  assert.throws(() => sign(env, fake(), path.join(tmp, "absent.md")), /review_unreadable/);
  assert.ok(!calls.some((call) => call.includes("-f")));
  const before = Math.floor(Date.now() / 1000);
  assert.equal(sign(env, fake()), `local_review_signed repo=o/r pr=7 head=${HEAD}`);
  const post = calls.at(-1);
  assert.equal(post[2], `repos/o/r/statuses/${HEAD}`);
  // Format vérifié par la porte (local-review.mjs).
  const key = crypto.createPublicKey({ key: Buffer.from(spki, "base64"), format: "der", type: "spki" });
  const [, exp, signature] = /^description=v2\.(\d+)\.([A-Za-z0-9_-]{86})$/.exec(post.at(-1));
  assert.ok(Number(exp) > before + 82_800 && Number(exp) <= Math.floor(Date.now() / 1000) + 86_400);
  assert.ok(crypto.verify(null, Buffer.from(`local-review/v2\no/r\n7\n${HEAD}\nmain\n${MERGE_BASE}\n${exp}\n`), key, Buffer.from(signature, "base64url")));
  fs.chmodSync(env.LOCAL_REVIEW_KEY, 0o644);
  assert.throws(() => sign(env, fake()), /key_permissions/);
  assert.throws(() => sign({ LOCAL_REVIEW_KEY: path.join(tmp, "absent") }, fake()), /key_unreadable/);
});
