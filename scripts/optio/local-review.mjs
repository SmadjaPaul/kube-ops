#!/usr/bin/env node
// PLT-768, D-2026-12-08-02 : voie de revue locale signée. Un agent du Mac sous mandat fait relire la tête exacte, puis
// signe (dépôt, PR, tête) avec une clé Ed25519 qui ne vit que sur le Mac. La porte factory-review vérifie la
// signature et publie `success` sans appel au modèle. La preuve est la signature, jamais l'identité GitHub : Optio
// peut remettre le jeton de l'utilisateur à une tâche. L'indépendance de la relecture reste déclarative.
//
//   node scripts/optio/local-review.mjs keygen      (Paul, une fois : crée la clé, affiche la clé publique)
//   node <clone sur main>/scripts/optio/local-review.mjs sign <PR>   (cwd : worktree propre, sur la tête relue)
// Toujours la copie de `main` : celle d'une PR non mergée pourrait lire la clé.
// Clé privée : LOCAL_REVIEW_KEY, sinon ~/.config/local-review/ed25519.pem. Elle n'est jamais affichée.
import crypto from "node:crypto";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

// Clés publiques admises (SPKI DER en base64). Liste vide : voie fermée.
export const LOCAL_REVIEW_KEYS = [];
export const STATUS_CONTEXT = "local-review";
const DESCRIPTION = /^v1\.([A-Za-z0-9_-]{86})$/;
const GREEN = ["success", "neutral", "skipped"];
const scripts = path.dirname(fileURLToPath(import.meta.url));

const payload = (repo, pr, head) => Buffer.from(`${STATUS_CONTEXT}/v1\n${repo}\n${pr}\n${head}\n`);
export const attest = (privateKey, repo, pr, head) => `v1.${crypto.sign(null, payload(repo, pr, head), privateKey).toString("base64url")}`;

export function verifies(description, keys, repo, pr, head) {
  const signature = DESCRIPTION.exec(description ?? "")?.[1];
  return Boolean(signature) && keys.some((spki) => {
    try {
      const key = crypto.createPublicKey({ key: Buffer.from(spki, "base64"), format: "der", type: "spki" });
      return key.asymmetricKeyType === "ed25519" && crypto.verify(null, payload(repo, pr, head), key, Buffer.from(signature, "base64url"));
    } catch {
      return false;
    }
  });
}

async function pages(get, url) {
  const all = [];
  for (let page = 1; page <= 10; page += 1) {
    const list = await get(`${url}?per_page=100&page=${page}`);
    all.push(...list);
    if (list.length < 100) return all;
  }
  throw new Error("list_incomplete");
}

// Chemins réservés : la liste et son jugement restent ceux de pr-scope-check.sh et pr-gate.sh (renommages, RBAC par
// contenu, liste incomplète). Une branche `optio/` factice impose le mode strict, quel que soit l'auteur : aucune
// approbation n'est fournie, et les bornes de taille s'appliquent aussi.
async function scope(get, pull, files, tmp) {
  // Le pod exécute un commit épinglé : une liste modifiée depuis sur la branche par défaut ferme la voie.
  for (const name of ["pr-scope-check.sh", "pr-gate.sh"]) {
    const current = await get(`contents/scripts/optio/${name}`);
    if (!Buffer.from(current.content, "base64").equals(fs.readFileSync(path.join(scripts, name)))) return "scope_list_stale";
  }
  if (!Number.isInteger(pull.changed_files)) return "scope_unreadable";
  const dir = fs.mkdtempSync(path.join(tmp, "scope-"));
  fs.writeFileSync(path.join(dir, "pull.json"), JSON.stringify({ user: { login: pull.user.login }, body: "", draft: false, auto_merge: null,
    head: { ref: "optio/local-review", sha: pull.head.sha }, changed_files: pull.changed_files }));
  fs.writeFileSync(path.join(dir, "files.json"), JSON.stringify(files));
  try {
    execFileSync("bash", [path.join(scripts, "pr-gate.sh"), "--pull", path.join(dir, "pull.json"), "--files", path.join(dir, "files.json")],
      { cwd: dir, env: { PATH: process.env.PATH, HOME: process.env.HOME, TMPDIR: dir }, stdio: "ignore", timeout: 60_000 });
    return null;
  } catch (error) {
    return error.status === 1 ? "scope_refused" : "scope_unreadable";
  }
}

// null : aucune attestation valide pour cette tête. "accepted", ou le code qui renvoie la PR à la revue du modèle.
// `get` lit sous /repos/<repo>/ ; une lecture en panne lève une erreur, jamais une acceptation.
export async function localReview({ get, repo, pull, keys, tmp, ciState, headRuns }) {
  const head = pull.head.sha;
  const statuses = await pages(get, `commits/${head}/statuses`);
  // Une signature valide suffit, quel que soit son rang : un statut parasite plus récent ne la masque pas.
  if (!statuses.some((status) => status.context === STATUS_CONTEXT && verifies(status.description, keys, repo, pull.number, head))) return null;
  const files = await pages(get, `pulls/${pull.number}/files`);
  // Lue en dernier : une tête inchangée ici couvre les lectures précédentes.
  const now = await get(`pulls/${pull.number}`);
  if (now.state !== "open" || now.head.sha !== head || now.base.ref !== now.base.repo.default_branch) return "pull_changed";
  if (now.draft !== false) return "draft";
  if (now.user?.type !== "User" || now.user.login.endsWith("[bot]") || now.head.ref.startsWith("optio/")) return "worker_lane";
  const words = [now.title, now.body, ...files.flatMap((file) => [file.filename, file.previous_filename])];
  if (words.some((word) => /mandat/i.test(word ?? ""))) return "owner_mandate";
  const refused = await scope(get, now, files, tmp);
  if (refused) return refused;
  // Les checks requis, puis aucun autre contrôle de la tête rouge ou en cours (plus strict que la revue du modèle).
  const required = await ciState(now);
  if (required) return required.reason;
  const latest = new Map();
  for (const run of (await headRuns(head)).sort((a, b) => a.id - b.id)) latest.set(`${run.app?.id}/${run.name}`, run);
  const own = (name) => name.startsWith("factory-review") || name === STATUS_CONTEXT;
  if ([...latest.values()].some((run) => !own(run.name) && !(run.status === "completed" && GREEN.includes(run.conclusion)))) return "checks_not_green";
  // L'API rend les statuts du plus récent au plus ancien : le premier de chaque contexte fait foi.
  const first = statuses.filter((status, index) => statuses.findIndex((other) => other.context === status.context) === index);
  if (first.some((status) => !own(status.context) && status.state !== "success")) return "checks_not_green";
  return "accepted";
}

export function cli([command, rawPr], env, run = execFileSync) {
  const fail = (code) => { throw new Error(code); };
  const file = env.LOCAL_REVIEW_KEY || path.join(env.HOME || os.homedir(), ".config/local-review/ed25519.pem");
  if (command === "keygen") {
    fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
    const { privateKey, publicKey } = crypto.generateKeyPairSync("ed25519");
    // `wx` : une clé existante n'est jamais écrasée.
    fs.writeFileSync(file, privateKey.export({ type: "pkcs8", format: "pem" }), { mode: 0o600, flag: "wx" });
    return `public_key=${publicKey.export({ type: "spki", format: "der" }).toString("base64")}`;
  }
  if (command !== "sign" || !/^[1-9]\d*$/.test(rawPr ?? "")) fail("usage");
  const out = (program, args) => run(program, args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  if (out("git", ["status", "--porcelain"])) fail("worktree_dirty");
  const { nameWithOwner: repo, defaultBranchRef } = JSON.parse(out("gh", ["repo", "view", "--json", "nameWithOwner,defaultBranchRef"]));
  const pull = JSON.parse(out("gh", ["pr", "view", rawPr, "--repo", repo, "--json", "headRefOid,state,isDraft,baseRefName"]));
  if (pull.state !== "OPEN" || pull.isDraft) fail("pull_not_ready");
  // Sur une autre base, le diff relu ne serait pas celui qui arrive sur la branche par défaut.
  if (pull.baseRefName !== defaultBranchRef.name) fail("base_refused");
  const head = out("git", ["rev-parse", "HEAD"]);
  if (head !== pull.headRefOid) fail("head_mismatch");
  let key;
  try {
    if (fs.statSync(file).mode & 0o077) fail("key_permissions");
    key = crypto.createPrivateKey(fs.readFileSync(file));
  } catch (error) {
    fail(error.message === "key_permissions" ? error.message : "key_unreadable");
  }
  if (key.asymmetricKeyType !== "ed25519") fail("key_unreadable");
  out("gh", ["api", `repos/${repo}/statuses/${head}`, "-f", "state=success", "-f", `context=${STATUS_CONTEXT}`,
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
