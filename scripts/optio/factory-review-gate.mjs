#!/usr/bin/env node
// PLT-768 : canal de confiance entre le reviewer et le publieur, dans un pod de factory-review-control.
// Il lit les PR ouvertes, relit chaque tête sans verdict de l'App relectrice, puis publie le verdict.
// Un refus n'est relu, sur le même SHA, que si le relecteur a changé (FACTORY_REVIEW_REVISION) ou si une
// entrée de review-rechecks.json, mergée sur la branche par défaut, déclare un faux positif.
// Chaque verdict est un nouveau check (les anciens restent), trois verdicts par SHA au plus, et un succès
// n'est jamais relu. Les têtes qui attendent depuis le plus longtemps passent d'abord.
// Aucun jeton de modèle avant la CI : chaque check requis par les règles de la branche de base (jamais ceux de
// la porte, donc aucun interblocage) doit être terminé et vert (success, neutral, skipped) sur la tête. Sinon rien
// n'est écrit sur GitHub, aucun essai ni aucune place de la file n'est consommé, et le passage suivant relit.
// Un workflow hors des règles (filtré par chemin ou non) n'est jamais attendu. Un check requis qui ne démarre pas
// laisse la tête sans revue (checks_missing) : les règles interdisent déjà son merge. Illisible : aucune revue.
// Voie locale (local-review.mjs, D-2026-12-08-02), fermée sans clé publique épinglée : une attestation signée admise
// publie `success` sans modèle, y compris après un refus du modèle sur la même tête (les refus restent). Sinon la
// PR suit la revue ordinaire.
// La clé de l'App et la clé du modèle ne quittent pas ce pod ; le reviewer n'a aucun outil et son
// processus ne reçoit pas la clé de l'App. Aucun verdict : aucun check `factory-review` (le check absent
// bloque) et le passage suivant réessaie, trois essais par tête, par fenêtre de 6 heures et par révision
// du relecteur (FACTORY_REVIEW_REVISION, changée seulement par une PR mergée). Une panne (modèle, budget,
// fetch) ne publie donc aucun refus définitif ; sa cause codée est écrite sur la marque d'essai.
// Une indisponibilité du fournisseur (quota, débit, erreur serveur, passerelle injoignable) ne compte pas comme
// essai : le passage ne lance plus d'autre revue et la tête attend 30 minutes. Délai du modèle, sortie tronquée
// ou invalide : vrais essais.
// Les PR de forks ne sont pas relues.
//
// Environnement : FACTORY_REVIEW_PUBLISH=enabled, FACTORY_REVIEW_REPO, AGENTGATEWAY_URL, AGENTGATEWAY_API_KEY.
// Secret monté : app-id et private-key.pem (FACTORY_REVIEW_APP_DIR).
import crypto from "node:crypto";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { main as runReview } from "./factory-review-run.mjs";
import { GATE_CHECK, publish } from "./factory-review-publish.mjs";
import { LOCAL_REVIEW_KEYS, localReview, STATUS_CONTEXT } from "./local-review.mjs";

// GitHub Actions et homelab-optio-factory (auteur des PR) : jamais relecteur.
const FORBIDDEN_APPS = [15368, 5928991];
// Refus liés au contenu : un nouvel essai donnerait le même résultat, `failure` est publié.
const FINAL = ["binary_change", "ambiguous_merge_base", "stale_merge_base"];
// GitHub compte ces conclusions comme réussies pour un check requis.
const GREEN = ["success", "neutral", "skipped"];
// Marque d'essai, jamais requise. Écrite avant le reviewer : un pod tué compte aussi.
export const ATTEMPT_CHECK = "factory-review-attempt";
const MAX_ATTEMPTS = 3;
const MAX_VERDICTS = 3;
// Causes d'indisponibilité du fournisseur, lues sur le titre de la marque d'essai (dernier mot).
const PROVIDER_DOWN = ["quota_exhausted", "rate_limited", "model_server_error", "gateway_unreachable"];
const PROVIDER_WAIT_MS = 30 * 60_000;
const providerDown = (mark) => PROVIDER_DOWN.includes(mark.output?.title?.split(" ").at(-1));
// [{"pr": N, "head": SHA, "reason": "...", "evidence": "..."}] : chaque entrée ouvre une seule nouvelle revue.
const RECHECKS = "scripts/optio/review-rechecks.json";
const ATTEMPT_WINDOW_MS = 6 * 3600_000;
const b64u = (value) => Buffer.from(value).toString("base64url");

function appJwt(appId, pem) {
  const now = Math.floor(Date.now() / 1000);
  const header = b64u(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64u(JSON.stringify({ iat: now - 60, exp: now + 540, iss: appId }));
  const data = `${header}.${claims}`;
  return `${data}.${b64u(crypto.sign("sha256", Buffer.from(data), pem))}`;
}

function fetchGit(dir, repo, shas) {
  const env = { PATH: process.env.PATH, HOME: os.tmpdir(), GIT_TERMINAL_PROMPT: "0", GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null" };
  if (!fs.existsSync(path.join(dir, "HEAD"))) execFileSync("git", ["init", "-q", "--bare", dir], { env });
  // Dépôt public : aucun jeton dans Git.
  execFileSync("git", ["-C", dir, "fetch", "-q", "--no-tags", `https://github.com/${repo}.git`, ...shas], { env, stdio: "ignore" });
}

export async function gate({ repo, appId, pem, env, tmp, max = 3, fetchImpl = fetch, review = runReview, git = fetchGit,
  localKeys = LOCAL_REVIEW_KEYS }) {
  if (!Number.isSafeInteger(appId) || appId < 1 || FORBIDDEN_APPS.includes(appId)) throw new Error("reviewer_app_refused");
  const api = async (url, token, body, method = body ? "POST" : "GET") => {
    const response = await fetchImpl(`https://api.github.com${url}`, {
      method, body: body && JSON.stringify(body), redirect: "error", signal: AbortSignal.timeout(30_000),
      headers: { authorization: `Bearer ${token}`, accept: "application/vnd.github+json", "x-github-api-version": "2022-11-28" },
    });
    if (!response.ok) throw new Error(`http_${response.status}`);
    return response.json();
  };
  const jwt = appJwt(appId, pem);
  const installation = await api(`/repos/${repo}/installation`, jwt);
  const { token } = await api(`/app/installations/${installation.id}/access_tokens`, jwt, {
    repositories: [repo.split("/")[1]], permissions: { checks: "write", contents: "read", pull_requests: "read" },
  });
  const checkRuns = async (head, name) =>
    (await api(`/repos/${repo}/commits/${head}/check-runs?check_name=${name}&app_id=${appId}&filter=all&per_page=100`, token)).check_runs;
  const revision = env.FACTORY_REVIEW_REVISION || "";
  const output = (head, reason) => ({ title: `${ATTEMPT_CHECK}: ${reason}`, summary: `head ${head}: ${reason}` });
  const done = [];
  // Lu sur la branche par défaut (jamais sur une PR). Illisible : aucune tête déjà jugée n'est relue.
  const rechecks = await api(`/repos/${repo}/contents/${RECHECKS}`, token)
    .then((file) => JSON.parse(Buffer.from(file.content, "base64").toString("utf8")))
    .then((list) => list.filter((entry) => entry?.reason && entry.evidence)).catch(() => null);
  if (!rechecks) console.error(JSON.stringify({ reason: "rechecks_unreadable" }));
  const skipped = (pull, reason, detail) => done.push({ pr: pull.number, head: pull.head.sha, conclusion: null, reason, ...detail });
  // Code court seulement : jamais le message brut d'une commande ni le corps d'une réponse.
  const errorCode = (error) => [error.cause?.code, error.message].find((value) => /^\w{1,60}$/.test(value ?? "")) ?? error.name;
  const failed = (pull, error) => skipped(pull, "pull_failed", { error: errorCode(error) });
  // Règles effectives de la branche de base : configuration du serveur, hors de portée d'une PR, lisible sans
  // permission de plus (Metadata). Tous les candidats visent la branche par défaut : une lecture par passage.
  let rules;
  const requiredChecks = async (branch) => {
    rules ??= api(`/repos/${repo}/rules/branches/${encodeURIComponent(branch)}?per_page=100`, token);
    const list = await rules;
    if (list.length >= 100) throw new Error("rules_incomplete");
    const wanted = list.filter((rule) => rule.type === "required_status_checks")
      .flatMap((rule) => rule.parameters.required_status_checks)
      .filter((check) => !check.context.startsWith(GATE_CHECK) && check.context !== STATUS_CONTEXT);
    if (!wanted.length) throw new Error("no_required_checks");
    return wanted;
  };
  const headRuns = async (head) => {
    const runs = [];
    for (let page = 1; page <= 5; page += 1) {
      const body = await api(`/repos/${repo}/commits/${head}/check-runs?filter=latest&per_page=100&page=${page}`, token);
      runs.push(...body.check_runs);
      if (runs.length >= body.total_count) return runs;
    }
    throw new Error("checks_incomplete");
  };
  // null : les checks requis sont verts. Sinon la raison codée (noms de checks issus des règles).
  const ciState = async (pull) => {
      const wanted = await requiredChecks(pull.base.ref);
      const runs = await headRuns(pull.head.sha);
      const states = wanted.map(({ context, integration_id: app }) => {
        // Relance ou événement répété : le check le plus récent fait foi.
        const run = runs.filter((item) => item.name === context && (app == null || item.app?.id === app)).sort((a, b) => b.id - a.id)[0];
        const state = !run ? "missing" : run.status !== "completed" ? "pending" : GREEN.includes(run.conclusion) ? "green" : "failed";
        return { context, state };
      });
      const state = ["failed", "pending", "missing"].find((kind) => states.some((check) => check.state === kind));
      return state ? { reason: `checks_${state}`, checks: states.filter((check) => check.state === state).map((check) => check.context) } : null;
  };
  const ciAdmits = async (pull) => {
    try {
      const waiting = await ciState(pull);
      if (waiting) skipped(pull, waiting.reason, { checks: waiting.checks });
      return !waiting;
    } catch (error) {
      skipped(pull, "checks_unreadable", { error: errorCode(error) });
      return false;
    }
  };
  // Vrai : attestation locale admise, `success` publié. Aucune place de la file ni aucun essai consommé.
  const attested = async (pull) => {
    const head = pull.head.sha;
    try {
      const gitDir = (current) => {
        const dir = path.join(tmp, "repo.git");
        git(dir, repo, [head, current.base.sha, `+refs/heads/${current.base.ref}:refs/gate/base`]);
        return dir;
      };
      const outcome = await localReview({ get: (url) => api(`/repos/${repo}/${url}`, token), repo, pull, keys: localKeys, tmp, ciState, requiredChecks, headRuns, gitDir });
      if (outcome !== "accepted") {
        if (outcome) skipped(pull, "local_review_refused", { why: outcome });
        return false;
      }
      await api(`/repos/${repo}/check-runs`, token, { name: GATE_CHECK, head_sha: head, external_id: STATUS_CONTEXT, status: "completed",
        conclusion: "success", output: { title: `${GATE_CHECK}: local_review_accepted`,
          summary: `PR #${pull.number}, head ${head}: attestation signée d'une revue locale, aucun appel au modèle (D-2026-12-08-02).` } });
      done.push({ pr: pull.number, head, conclusion: "success", reason: "local_review_accepted" });
      return true;
    } catch (error) {
      skipped(pull, "local_review_unreadable", { error: errorCode(error) });
      return false;
    }
  };
  const queue = [];
  for (const pull of await api(`/repos/${repo}/pulls?state=open&per_page=100`, token)) {
    if (pull.draft || pull.base.ref !== pull.base.repo.default_branch) continue;
    // Fork : n'importe qui peut en ouvrir et faire dépenser le budget du modèle.
    if (pull.head.repo?.full_name?.toLowerCase() !== repo.toLowerCase()) continue;
    const head = pull.head.sha;
    // Une PR en erreur n'arrête pas le passage.
    try {
      const asked = (rechecks ?? []).filter((entry) => entry.pr === pull.number && entry.head === head).length;
      const key = asked ? `${revision}#${asked}` : revision;
      const verdicts = (await checkRuns(head, GATE_CHECK)).filter((check) => check.status === "completed");
      // Un succès n'est jamais relu.
      if (verdicts.some((check) => check.conclusion !== "failure")) continue;
      if (localKeys.length && (await attested(pull))) continue;
      // Liste de rechecks illisible : une première revue seulement.
      if (verdicts.length >= MAX_VERDICTS || (!rechecks && verdicts.length) ||
          verdicts.some((check) => (check.external_id || "") === key)) continue;
      if (!(await ciAdmits(pull))) continue;
      const marks = await checkRuns(head, ATTEMPT_CHECK);
      // Première revue : trois essais par fenêtre. Relecture d'un refus : trois essais en tout.
      // Une marque sans date compte : le budget du modèle reste borné.
      const recent = marks.filter((mark) => (mark.external_id || "") === key && !providerDown(mark) &&
        (verdicts.length > 0 || !(Date.parse(mark.started_at) < Date.now() - ATTEMPT_WINDOW_MS)));
      if (recent.length >= MAX_ATTEMPTS) {
        done.push({ pr: pull.number, head, conclusion: null, reason: "retries_paused" });
        continue;
      }
      // Attente : depuis le dernier essai sur cette tête, sinon depuis son arrivée sur GitHub (date serveur de
      // ses check suites, pas celle du commit). Un push sur une vieille PR ne passe donc pas devant.
      const tried = Math.max(0, ...marks.map((mark) => Date.parse(mark.started_at) || 0));
      if (tried > Date.now() - PROVIDER_WAIT_MS && marks.some((mark) => Date.parse(mark.started_at) === tried && providerDown(mark))) {
        done.push({ pr: pull.number, head, conclusion: null, reason: "provider_wait" });
        continue;
      }
      const pushed = tried ? [] : (await api(`/repos/${repo}/commits/${head}/check-suites?per_page=100`, token)).check_suites ?? [];
      const arrived = pushed.map((suite) => Date.parse(suite.created_at)).filter(Number.isFinite);
      const since = tried || (arrived.length ? Math.min(...arrived) : Date.parse(pull.created_at) || 0);
      queue.push({ pull, head, key, since });
    } catch (error) {
      failed(pull, error);
    }
  }
  queue.sort((a, b) => a.since - b.since || a.pull.number - b.pull.number);
  let spent = 0;
  for (const { pull, head, key } of queue) {
    if (spent >= max) break;
    try {
      // Relu juste avant la dépense : la revue précédente peut avoir duré neuf minutes.
      const current = await api(`/repos/${repo}/pulls/${pull.number}`, token);
      if (current.state !== "open" || current.draft !== false || current.head.sha !== head || current.base.ref !== pull.base.ref) {
        skipped(pull, "pull_changed");
        continue;
      }
      if (!(await ciAdmits(pull))) continue;
      spent += 1;
      const mark = await api(`/repos/${repo}/check-runs`, token, { name: ATTEMPT_CHECK, head_sha: head, external_id: key,
        status: "completed", conclusion: "neutral", output: output(head, "attempt") });
      const started = Date.now();
      const out = path.join(tmp, `record-${pull.number}.json`);
      const dir = path.join(tmp, "repo.git");
      git(dir, repo, [head, pull.base.sha, `+refs/heads/${pull.base.ref}:refs/gate/base`]);
      const reviewed = (await review(["--git", dir, "--repo", repo, "--pr", String(pull.number), "--head", head, "--base", pull.base.sha,
        "--job", env.FACTORY_REVIEW_JOB || "/opt/harness/pi/review-job.mjs",
        "--bundles", env.FACTORY_BUNDLES_ROOT || "/opt/factory-bundles", "--out", out], env)).out;
      let result = { conclusion: null, reason: reviewed.reason, cause: reviewed.cause, exit: reviewed.exit, signal: reviewed.signal };
      if (reviewed.verdict || FINAL.includes(reviewed.reason)) {
        result = await publish({ repo, pr: pull.number, head, appId, token, fetchImpl, taskId: reviewed.taskId, externalId: key,
          record: reviewed.verdict ? JSON.parse(fs.readFileSync(out, "utf8")) : null,
          refusal: reviewed.verdict ? undefined : reviewed.reason,
          envelopeSha256: reviewed.envelopeSha256, envelopeNonce: reviewed.envelopeNonce, locations: reviewed.locations });
      } else {
        // Même marque, mise à jour : aucun essai de plus. Une panne ici ne change rien au résultat.
        await api(`/repos/${repo}/check-runs/${mark.id}`, token,
          { output: output(head, [reviewed.reason, reviewed.cause].filter(Boolean).join(" ")) }, "PATCH").catch(() => {});
      }
      done.push({ pr: pull.number, head, ...result, seconds: Math.round((Date.now() - started) / 1000), usage: reviewed.usage });
      // Fournisseur indisponible : les revues suivantes de ce passage échoueraient aussi.
      if (PROVIDER_DOWN.includes(result.cause)) break;
    } catch (error) {
      failed(pull, error);
    }
  }
  return done;
}

// Passage en erreur visible (code de sortie non nul), après toutes les PR.
export const passFailed = (lines) => lines.some((line) => ["pull_failed", "checks_unreadable", "local_review_unreadable"].includes(line.reason));

async function main(env) {
  if (env.FACTORY_REVIEW_PUBLISH !== "enabled") return [{ reason: "disabled" }];
  if (!env.AGENTGATEWAY_URL || !env.AGENTGATEWAY_API_KEY || !env.FACTORY_REVIEW_REPO) throw new Error("configuration_missing");
  const dir = env.FACTORY_REVIEW_APP_DIR || "/var/run/secrets/factory-review/github-app";
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "factory-review-gate-"));
  try {
    return await gate({ repo: env.FACTORY_REVIEW_REPO, appId: Number(fs.readFileSync(path.join(dir, "app-id"), "utf8").trim()),
      pem: fs.readFileSync(path.join(dir, "private-key.pem"), "utf8"), env, tmp });
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const lines = await main(process.env);
    for (const line of lines) console.log(JSON.stringify(line));
    if (passFailed(lines)) process.exitCode = 1;
  } catch (error) {
    // Code court seulement : jamais le jeton, la clé ni le corps d'une réponse.
    console.error(JSON.stringify({ error: /^[a-z0-9_]+$/.test(error.message) ? error.message : "gate_failed" }));
    process.exitCode = 1;
  }
}
