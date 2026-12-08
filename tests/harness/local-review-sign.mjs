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

test("signataire : copie de main, tête propre et exacte, ni mandat ni chemin réservé ; clé jamais affichée ni écrasée", () => {
  const env = { LOCAL_REVIEW_KEY: path.join(tmp, "keys", "ed25519.pem") };
  const spki = /^public_key=([A-Za-z0-9+/=]+)$/.exec(cli(["keygen"], env))[1];
  assert.equal(fs.statSync(env.LOCAL_REVIEW_KEY).mode & 0o777, 0o600);
  assert.throws(() => cli(["keygen"], env), /EEXIST/);
  const calls = [];
  const fake = ({ dirty = "", head = HEAD, view = {}, files = ["docs/a.md"], stale } = {}) => (program, args) => {
    calls.push([program, ...args]);
    if (args[2] === "fetch") return "";
    if (args[2] === "rev-parse") return args[3].split("/").at(-1);
    if (args[2] === "hash-object") return path.basename(args[3]) === stale ? "other" : path.basename(args[3]);
    if (args[0] === "status") return dirty;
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
    [{ files: [".github/workflows/x.yaml"] }, /scope_refused/], [{ files: ["docs/a.md", "AGENTS.md"] }, /scope_refused/]]) {
    assert.throws(() => cli(["sign", "7"], env, fake(options)), code);
  }
  assert.ok(!calls.some((call) => call.includes("-f")));
  assert.equal(cli(["sign", "7"], env, fake()), `local_review_signed repo=o/r pr=7 head=${HEAD}`);
  const post = calls.at(-1);
  assert.equal(post[2], `repos/o/r/statuses/${HEAD}`);
  // Format vérifié par la porte (local-review.mjs).
  const key = crypto.createPublicKey({ key: Buffer.from(spki, "base64"), format: "der", type: "spki" });
  const signature = Buffer.from(post.at(-1).slice("description=v1.".length), "base64url");
  assert.ok(crypto.verify(null, Buffer.from(`local-review/v1\no/r\n7\n${HEAD}\n`), key, signature));
  fs.chmodSync(env.LOCAL_REVIEW_KEY, 0o644);
  assert.throws(() => cli(["sign", "7"], env, fake()), /key_permissions/);
  assert.throws(() => cli(["sign", "7"], { LOCAL_REVIEW_KEY: path.join(tmp, "absent") }, fake()), /key_unreadable/);
});
