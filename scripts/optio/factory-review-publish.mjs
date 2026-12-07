#!/usr/bin/env node
// PLT-768 : publieur strict du check `factory-review` sur un SHA exact.
// GitHub compte `neutral` et `skipped` comme réussis, et PR-Agent publie needs_review en `neutral`.
// Ce publieur conclut `success` seulement si le check « PR Agent - Review » de l'App du relecteur est
// `completed` / `success` sur la tête attendue de la PR. Tout le reste donne `failure`.
//
// Désactivé par défaut : sans FACTORY_REVIEW_PUBLISH=enabled, aucun appel réseau.
// Usage : node factory-review-publish.mjs --repo owner/nom --pr N --head SHA --reviewer-app-id ID
// Environnement : GH_TOKEN = jeton d'installation de l'App du relecteur (jamais celui de la Factory).
// Sortie : une ligne JSON. Code 0 : success publié ou désactivé ; 1 : failure ; 2 : usage ou publication impossible.
import fs from "node:fs";
import { fileURLToPath } from "node:url";

export const SOURCE_CHECK = "PR Agent - Review";
export const GATE_CHECK = "factory-review";
const ACTIONS_APP_ID = 15368;
const SHA = /^[0-9a-f]{40}$/;
const REPO = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;

// Décision pure. `pull` et `checks` sont les réponses de l'API ; absentes ou malformées = failure.
export function decide({ head, appId, pull, checks }) {
  const refuse = (reason) => ({ conclusion: "failure", reason });
  if (pull?.state !== "open" || !SHA.test(pull?.head?.sha ?? "")) return refuse("pull_unreadable");
  if (pull.head.sha !== head) return refuse("head_moved");
  const runs = checks?.check_runs;
  if (!Array.isArray(runs) || checks.total_count !== runs.length) return refuse("checks_unreadable");
  const named = runs.filter((run) => run?.name === SOURCE_CHECK);
  const own = named.filter((run) => run.app?.id === appId);
  if (own.length === 0) return refuse(named.length ? "wrong_identity" : "no_verdict");
  if (own.some((run) => run.head_sha !== head)) return refuse("sha_mismatch");
  if (own.some((run) => run.status !== "completed")) return refuse("review_pending");
  if (own.some((run) => run.conclusion !== "success")) return refuse("verdict_not_pass");
  return { conclusion: "success", reason: "pass" };
}

export async function publish({ repo, pr, head, appId, token, fetchImpl = fetch }) {
  const api = async (path, body) => {
    const response = await fetchImpl(`https://api.github.com/repos/${repo}/${path}`, {
      method: body ? "POST" : "GET",
      headers: { authorization: `Bearer ${token}`, accept: "application/vnd.github+json", "x-github-api-version": "2022-11-28" },
      body: body && JSON.stringify(body),
      redirect: "error",
      signal: AbortSignal.timeout(30_000),
    });
    if (!response.ok) throw new Error(`http_${response.status}`);
    return response.json();
  };
  const read = (path) => api(path).catch(() => null);
  const checks = await read(`commits/${head}/check-runs?check_name=${encodeURIComponent(SOURCE_CHECK)}&per_page=100`);
  // La tête est lue après le verdict : un push pendant la lecture est vu.
  const pull = await read(`pulls/${pr}`);
  const result = decide({ head, appId, pull, checks });
  const created = await api("check-runs", {
    name: GATE_CHECK,
    head_sha: head,
    status: "completed",
    conclusion: result.conclusion,
    output: { title: `${GATE_CHECK}: ${result.reason}`, summary: `PR #${pr}, head ${head}: ${result.reason}` },
  });
  // Le jeton doit être celui de l'App attendue, sinon le ruleset ignore le check publié.
  if (created?.app?.id !== appId) throw new Error("publisher_identity_mismatch");
  return result;
}

export async function main(argv, env, fetchImpl) {
  const done = (code, out) => ({ code, out });
  if (env.FACTORY_REVIEW_PUBLISH !== "enabled") return done(0, { published: false, reason: "disabled" });
  const opt = {};
  for (let i = 0; i < argv.length; i += 2) opt[argv[i]] = argv[i + 1];
  const { "--repo": repo, "--pr": pr, "--head": head, "--reviewer-app-id": rawId } = opt;
  const appId = Number(rawId);
  const valid = argv.length === 8 && REPO.test(repo ?? "") && /^[1-9]\d*$/.test(pr ?? "") && SHA.test(head ?? "") &&
    Number.isSafeInteger(appId) && appId > 0 && appId !== ACTIONS_APP_ID;
  if (!valid || !env.GH_TOKEN) return done(2, { published: false, reason: "usage" });
  try {
    const result = await publish({ repo, pr: Number(pr), head, appId, token: env.GH_TOKEN, fetchImpl });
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
