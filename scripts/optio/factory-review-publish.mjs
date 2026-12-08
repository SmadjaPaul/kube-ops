#!/usr/bin/env node
// PLT-768 : publieur strict du check `factory-review` sur un SHA exact.
// GitHub compte `neutral` et `skipped` comme réussis : ce publieur ne conclut que `success` ou `failure`.
// `success` exige un verdict explicite `approve`, vérifié par checkVerdictRecord (tête, merge-base,
// enveloppe, constats), une PR ouverte sur la branche par défaut et un relecteur distinct de l'auteur.
// Le check « PR Agent - Review » n'est pas lu : PR-Agent 0.51.0 peut conclure `success` sans verdict du
// modèle (merge_verdict.py : verdict absent = aucun veto).
//
// Désactivé par défaut : sans FACTORY_REVIEW_PUBLISH=enabled, aucun appel réseau.
// Usage : node factory-review-publish.mjs --repo owner/nom --pr N --head SHA --reviewer-app-id ID
//           --record FICHIER --task-id ID --envelope-sha256 HEX --envelope-nonce HEX
// Le verdict et son enveloppe viennent d'un canal de confiance, jamais de la PR ni de son auteur.
// Environnement : GH_TOKEN = jeton d'installation de l'App du relecteur (jamais celui de la Factory).
// Sortie : une ligne JSON. Code 0 : success publié ou désactivé ; 1 : failure ; 2 : usage ou publication impossible.
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import { checkVerdictRecord } from "./review-verdict-check.mjs";

export const GATE_CHECK = "factory-review";
// GitHub Actions et homelab-optio-factory (auteur des PR) : jamais relecteur.
const FORBIDDEN_APPS = [15368, 5928991];
const FORBIDDEN_AUTHOR = "homelab-optio-factory";
const SHA = /^[0-9a-f]{40}$/;
const REPO = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;

// Décision pure. Toute réponse absente ou malformée donne failure.
export function decide({ repo, pr, head, slug, pull, mergeBase, record, taskId, envelopeSha256, envelopeNonce }) {
  const refuse = (reason) => ({ conclusion: "failure", reason });
  if (pull?.state !== "open" || !SHA.test(pull?.head?.sha ?? "")) return refuse("pull_unreadable");
  if (pull.head.sha !== head) return refuse("head_moved");
  const author = pull.user?.login;
  if (!slug || !author) return refuse("identity_unreadable");
  if (slug === FORBIDDEN_AUTHOR || author === `${slug}[bot]`) return refuse("reviewer_is_author");
  const base = pull.base;
  if (!base?.ref || base.ref !== base.repo?.default_branch || base.repo.full_name?.toLowerCase() !== repo.toLowerCase()) {
    return refuse("base_refused");
  }
  if (!SHA.test(mergeBase ?? "")) return refuse("base_unreadable");
  const envelope = { repo: repo.toLowerCase(), pr, sha256: envelopeSha256, nonce: envelopeNonce, head };
  const code = checkVerdictRecord(record, { taskId, envelope, headSha: head, mergeBase });
  return code === null ? { conclusion: "success", reason: "pass" } : refuse(code);
}

const LOCATION = /^(blocking|major|minor|info) [\w./@+-]+(:\d+)?$/;
// Motif d'un refus : valeurs déjà validées par checkVerdictRecord et emplacements filtrés par l'adaptateur.
const explain = (record, locations) => [
  `verdict=${record.verdict} blocking=${record.blocking} escalation=${record.escalation_reason ?? "none"}`,
  ...locations.filter((location) => LOCATION.test(location)).map((location) => `- \`${location}\``),
].join("\n");

export async function publish({ appId, token, fetchImpl = fetch, locations = [], externalId, ...input }) {
  const { repo, pr, head } = input;
  const api = async (path, method = "GET", body) => {
    const response = await fetchImpl(`https://api.github.com/repos/${repo}/${path}`, {
      method,
      headers: { authorization: `Bearer ${token}`, accept: "application/vnd.github+json", "x-github-api-version": "2022-11-28" },
      body: body && JSON.stringify(body),
      redirect: "error",
      signal: AbortSignal.timeout(30_000),
    });
    if (!response.ok) throw new Error(`http_${response.status}`);
    return response.json();
  };
  const read = (path) => api(path).catch(() => null);
  // Ouvert sans conclusion (bloquant) : la réponse prouve l'identité du jeton avant tout success.
  const created = await api("check-runs", "POST", { name: GATE_CHECK, head_sha: head, status: "in_progress",
    // Révision du relecteur qui a produit ce verdict (porte : relecture d'un refus).
    external_id: externalId });
  if (created?.app?.id !== appId) throw new Error("publisher_identity_mismatch");
  const pull = await read(`pulls/${pr}`);
  const compare = SHA.test(pull?.base?.sha ?? "") ? await read(`compare/${pull.base.sha}...${head}`) : null;
  const result = decide({ ...input, slug: created.app.slug, pull, mergeBase: compare?.merge_base_commit?.sha });
  await api(`check-runs/${created.id}`, "PATCH", {
    status: "completed",
    conclusion: result.conclusion,
    output: { title: `${GATE_CHECK}: ${result.reason}`, summary: `PR #${pr}, head ${head}: ${result.reason}` +
      (result.reason === "verdict_not_approve" ? `\n\n${explain(input.record, locations)}` : "") },
  });
  return result;
}

export async function main(argv, env, fetchImpl) {
  const done = (code, out) => ({ code, out });
  if (env.FACTORY_REVIEW_PUBLISH !== "enabled") return done(0, { published: false, reason: "disabled" });
  const opt = {};
  for (let i = 0; i < argv.length; i += 2) opt[argv[i]] = argv[i + 1];
  const { "--repo": repo, "--pr": pr, "--head": head, "--reviewer-app-id": rawId, "--record": file } = opt;
  const { "--task-id": taskId, "--envelope-sha256": envelopeSha256, "--envelope-nonce": envelopeNonce } = opt;
  const appId = Number(rawId);
  const valid = argv.length === 16 && file && taskId && envelopeSha256 && envelopeNonce && REPO.test(repo ?? "") && /^[1-9]\d*$/.test(pr ?? "") && SHA.test(head ?? "") &&
    Number.isSafeInteger(appId) && appId > 0 && !FORBIDDEN_APPS.includes(appId);
  if (!valid || !env.GH_TOKEN) return done(2, { published: false, reason: "usage" });
  let record = null;
  try {
    record = JSON.parse(fs.readFileSync(file, "utf8"));
  } catch {
    // Verdict absent ou illisible : failure publié.
  }
  try {
    const result = await publish({ repo, pr: Number(pr), head, appId, record, taskId, envelopeSha256, envelopeNonce,
      token: env.GH_TOKEN, fetchImpl });
    return done(result.conclusion === "success" ? 0 : 1, { published: true, ...result, head });
  } catch (error) {
    // Pas de message brut : seulement un code court, jamais le jeton ni le corps de la réponse.
    const reason = /^(http_\d{3}|publisher_identity_mismatch)$/.test(error.message) ? error.message : "publish_failed";
    return done(2, { published: false, reason });
  }
}

function isMain() {
  try {
    return fs.realpathSync(process.argv[1] || "") === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isMain()) {
  const { code, out } = await main(process.argv.slice(2), process.env);
  process.stdout.write(JSON.stringify(out) + "\n");
  process.exitCode = code;
}
