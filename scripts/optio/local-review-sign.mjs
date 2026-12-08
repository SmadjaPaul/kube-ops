#!/usr/bin/env node
// PLT-768, D-2026-12-08-02 : signataire de la voie de revue locale. La porte factory-review (local-review.mjs) vérifie
// la signature Ed25519 de (dépôt, PR, tête) ; la clé privée ne vit que sur le Mac et n'est jamais affichée.
//
//   node scripts/optio/local-review-sign.mjs keygen      (Paul, une fois : crée la clé, affiche la clé publique)
//   node <clone sur main>/scripts/optio/local-review-sign.mjs sign <PR>   (cwd : worktree propre, sur la tête relue)
// Clé privée : LOCAL_REVIEW_KEY, sinon ~/.config/local-review/ed25519.pem.
// Les refus d'ici évitent une signature par erreur ; ils n'arrêtent pas une copie hostile. La porte juge à nouveau.
import crypto from "node:crypto";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const scripts = path.dirname(fileURLToPath(import.meta.url));
const attest = (privateKey, repo, pr, head) =>
  `v1.${crypto.sign(null, Buffer.from(`local-review/v1\n${repo}\n${pr}\n${head}\n`), privateKey).toString("base64url")}`;
const fail = (code) => { throw new Error(code); };

// Même jugement que la porte : pr-gate.sh en mode strict (branche `optio/` factice, aucune approbation).
function reserved(pull, files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "local-review-sign-"));
  try {
    fs.writeFileSync(path.join(dir, "pull.json"), JSON.stringify({ user: { login: pull.user.login }, body: "", draft: false, auto_merge: null,
      head: { ref: "optio/local-review", sha: pull.head.sha }, changed_files: pull.changed_files }));
    fs.writeFileSync(path.join(dir, "files.json"), JSON.stringify(files));
    execFileSync("bash", [path.join(scripts, "pr-gate.sh"), "--pull", path.join(dir, "pull.json"), "--files", path.join(dir, "files.json")],
      { cwd: dir, stdio: "ignore", timeout: 60_000 });
    return false;
  } catch {
    return true;
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

export function cli([command, rawPr], env, run = execFileSync) {
  const file = env.LOCAL_REVIEW_KEY || path.join(env.HOME || os.homedir(), ".config/local-review/ed25519.pem");
  if (command === "keygen") {
    fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
    const { privateKey, publicKey } = crypto.generateKeyPairSync("ed25519");
    // `wx` : une clé existante n'est jamais écrasée.
    fs.writeFileSync(file, privateKey.export({ type: "pkcs8", format: "pem" }), { mode: 0o600, flag: "wx" });
    const spki = publicKey.export({ type: "spki", format: "der" }).toString("base64");
    return `public_key=${spki}`;
  }
  if (command !== "sign" || !/^[1-9]\d*$/.test(rawPr ?? "")) fail("usage");
  const out = (program, args) => run(program, args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], maxBuffer: 16_000_000 }).trim();
  // La copie exécutée et ses juges sont ceux de origin/main : ni une branche de PR, ni un clone en retard.
  try {
    out("git", ["-C", scripts, "fetch", "-q", "origin", "main"]);
    for (const name of ["local-review-sign.mjs", "pr-gate.sh", "pr-scope-check.sh"]) {
      const wanted = out("git", ["-C", scripts, "rev-parse", `origin/main:scripts/optio/${name}`]);
      if (out("git", ["-C", scripts, "hash-object", path.join(scripts, name)]) !== wanted) fail("script_stale");
    }
  } catch {
    fail("script_stale");
  }
  if (out("git", ["status", "--porcelain"])) fail("worktree_dirty");
  const gh = (...args) => JSON.parse(out("gh", args));
  const { nameWithOwner: repo } = gh("repo", "view", "--json", "nameWithOwner");
  const files = gh("api", "--paginate", "--slurp", `repos/${repo}/pulls/${rawPr}/files?per_page=100`).flat();
  // Lue après les fichiers : la tête comparée ensuite les couvre.
  const pull = gh("api", `repos/${repo}/pulls/${rawPr}`);
  if (pull.state !== "open" || pull.draft !== false) fail("pull_not_ready");
  // Sur une autre base, le diff relu ne serait pas celui qui arrive sur la branche par défaut.
  if (pull.base.ref !== pull.base.repo.default_branch) fail("base_refused");
  const head = out("git", ["rev-parse", "HEAD"]);
  if (head !== pull.head.sha) fail("head_mismatch");
  const words = [pull.title, pull.body, ...files.flatMap((item) => [item.filename, item.previous_filename])];
  if (words.some((word) => /mandat/i.test(word ?? ""))) fail("owner_mandate");
  if (reserved(pull, files)) fail("scope_refused");
  let key;
  try {
    if (fs.statSync(file).mode & 0o077) fail("key_permissions");
    key = crypto.createPrivateKey(fs.readFileSync(file));
  } catch (error) {
    fail(error.message === "key_permissions" ? error.message : "key_unreadable");
  }
  if (key.asymmetricKeyType !== "ed25519") fail("key_unreadable");
  out("gh", ["api", `repos/${repo}/statuses/${head}`, "-f", "state=success", "-f", "context=local-review",
    "-f", `description=${attest(key, repo, Number(rawPr), head)}`]);
  return `local_review_signed repo=${repo} pr=${rawPr} head=${head}`;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    console.log(cli(process.argv.slice(2), process.env));
  } catch (error) {
    console.error(`local-review: ${/^[a-z_]+$/.test(error.message) ? error.message : "failed"}`);
    process.exitCode = 1;
  }
}
