#!/usr/bin/env node
// PLT-768, D-2026-12-08-02 : voie de revue locale signée, côté porte. Un agent du Mac sous mandat fait relire la tête
// exacte puis signe (dépôt, PR, tête) avec local-review-sign.mjs et une clé Ed25519 qui ne vit que sur le Mac. La porte
// vérifie la signature et publie `success` sans appel au modèle. La preuve est la signature, jamais l'identité GitHub :
// Optio peut remettre le jeton de l'utilisateur à une tâche. L'indépendance de la relecture reste déclarative.
import crypto from "node:crypto";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

// Clés publiques admises (SPKI DER en base64). Liste vide : voie fermée.
export const LOCAL_REVIEW_KEYS = [];
export const STATUS_CONTEXT = "local-review";
const DESCRIPTION = /^v1\.([A-Za-z0-9_-]{86})$/;
const GREEN = ["success", "neutral", "skipped"];
const scripts = path.dirname(fileURLToPath(import.meta.url));

const payload = (repo, pr, head) => Buffer.from(`${STATUS_CONTEXT}/v1\n${repo}\n${pr}\n${head}\n`);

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
  // Le pod exécute un commit épinglé : une liste ou une clé modifiée depuis sur la branche par défaut ferme la voie.
  for (const name of ["pr-scope-check.sh", "pr-gate.sh", "local-review.mjs"]) {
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

// Mêmes refus que la revue du modèle : binaire (0 ligne dans la borne de taille), base de fusion multiple ou périmée
// (kube-ops#2511). `refs/gate/base` est la pointe courante de la branche de base.
function content(dir, base, head) {
  const git = (...args) => execFileSync("git", ["-C", dir, ...args], { encoding: "utf8", maxBuffer: 4_000_000, stdio: ["ignore", "pipe", "ignore"] }).trim();
  const mergeBase = git("merge-base", base, head);
  const bases = git("merge-base", "--all", "refs/gate/base", head).split("\n");
  if (bases.length !== 1 || git("merge-base", "--all", base, head) !== mergeBase) return "ambiguous_merge_base";
  if (bases[0] !== mergeBase) return "stale_merge_base";
  return /^-\t-\t/m.test(git("diff", "--ignore-submodules=none", "--numstat", "--no-renames", mergeBase, head)) ? "binary_change" : null;
}

// null : aucune attestation valide pour cette tête. "accepted", ou le code qui renvoie la PR à la revue du modèle.
// `get` lit sous /repos/<repo>/ ; une lecture en panne lève une erreur, jamais une acceptation.
export async function localReview({ get, repo, pull, keys, tmp, ciState, headRuns, gitDir }) {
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
  const own = (name) => name.startsWith("factory-review") || name === STATUS_CONTEXT;
  // Tous les runs, sans dédoublonner par nom : deux workflows peuvent porter le même job.
  if ((await headRuns(head)).some((run) => !own(run.name) && !(run.status === "completed" && GREEN.includes(run.conclusion)))) return "checks_not_green";
  // L'API rend les statuts du plus récent au plus ancien : le premier de chaque contexte fait foi.
  const first = statuses.filter((status, index) => statuses.findIndex((other) => other.context === status.context) === index);
  if (first.some((status) => !own(status.context) && status.state !== "success")) return "checks_not_green";
  return content(gitDir(now), now.base.sha, head) ?? "accepted";
}
