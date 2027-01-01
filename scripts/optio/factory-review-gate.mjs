#!/usr/bin/env node
// PLT-768 : canal de confiance entre le reviewer et le publieur, dans un pod de factory-review-control.
// Il lit les PR ouvertes, relit chaque tête sans verdict de l'App relectrice, puis publie le verdict.
// Un refus n'est relu, sur le même SHA, que si le relecteur a changé (FACTORY_REVIEW_REVISION) ou si une
// entrée de review-rechecks.json, mergée sur la branche par défaut, déclare un faux positif.
// Chaque verdict est un nouveau check (les anciens restent), trois verdicts du modèle par SHA au plus, et un succès
// du modèle n'est jamais relu. Le verdict le plus récent fait foi. Les têtes qui attendent depuis le plus longtemps
// passent d'abord.
// Aucun jeton de modèle avant la CI : chaque check requis par les règles de la branche de base (jamais ceux de
// la porte, donc aucun interblocage) doit être terminé et vert (success, neutral, skipped) sur la tête. Sinon rien
// n'est écrit sur GitHub, aucun essai ni aucune place de la file n'est consommé, et le passage suivant relit.
// Un workflow hors des règles (filtré par chemin ou non) n'est jamais attendu. Un check requis qui ne démarre pas
// laisse la tête sans revue (checks_missing) : les règles interdisent déjà son merge. Illisible : aucune revue.
// Voie locale (local-review.mjs, D-2026-12-08-02), fermée sans clé publique épinglée : une attestation signée admise
// publie `success` sans modèle, y compris après un refus du modèle sur la même tête (les refus restent). Sinon la
// PR suit la revue ordinaire. Révocations (local_review_stale ; plus de base_overlap depuis le 18/12/2026) : docs/operations/optio-pi-merge.md.
// La clé de l'App et la clé du modèle ne quittent pas ce pod ; le reviewer n'a aucun outil et son
// processus ne reçoit pas la clé de l'App. Aucun verdict : aucun check `factory-review` (le check absent
// bloque) et le passage suivant réessaie, trois essais par tête, par fenêtre de 6 heures et par révision
// du relecteur (FACTORY_REVIEW_REVISION, changée seulement par une PR mergée). Une panne (modèle, budget,
// fetch) ne publie donc aucun refus définitif ; sa cause codée est écrite sur la marque d'essai.
// Une indisponibilité du fournisseur (quota, débit, erreur serveur, passerelle injoignable) ne compte pas comme
// essai : le passage ne lance plus d'autre revue et la tête attend 30 minutes. Délai du modèle, sortie tronquée
// ou invalide : vrais essais.
// Les PR de forks ne sont pas relues.
// Plusieurs dépôts (PLT-1027) : un seul moteur, un jeton limité à chaque dépôt, trois revues par passage en tout. Chaque
// dépôt doit être activé au registre factory-merge-policy.json. Le premier servi est tiré au sort à chaque passage : aucun
// dépôt n'épuise toujours le budget avant les autres. `protection: none` (aucune règle serveur à lire) : les checks
// attendus sont ceux du registre, et la voie locale est fermée. Une panne d'un dépôt n'arrête pas les suivants.
//
// Environnement : FACTORY_REVIEW_PUBLISH=enabled, FACTORY_REVIEW_REPO (un dépôt, ou plusieurs séparés par des virgules,
// ordre indifférent), AGENTGATEWAY_URL, AGENTGATEWAY_API_KEY.
// Secret monté : app-id et private-key.pem (FACTORY_REVIEW_APP_DIR).
import crypto from "node:crypto";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { policyFor, REGISTRY } from "./factory-merge-decide.mjs";
import { gitEnv } from "./factory-merge-git.mjs";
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
// external_id des checks de la porte qui ne sont pas des verdicts du modèle : ni borne ni clé de relecture.
const OVERLAP = "base-overlap";
// Codes qui laissent un succès local en place : accepté, ou course avec la liste des PR. `scope_unreadable` est une
// panne. Tout autre code de localReview, null ou inconnu compris, révoque.
const LOCAL_KEPT = ["accepted", "pull_changed", "draft"];
// Causes d'indisponibilité du fournisseur, lues sur le titre de la marque d'essai (dernier mot).
const PROVIDER_DOWN = ["quota_exhausted", "rate_limited", "model_server_error", "gateway_unreachable"];
const PROVIDER_WAIT_MS = 30 * 60_000;
const providerDown = (mark) => PROVIDER_DOWN.includes(mark.output?.title?.split(" ").at(-1));
// [{"pr": N, "head": SHA, "reason": "...", "evidence": "..."}] : chaque entrée ouvre une seule nouvelle revue.
// Une seule source pour tous les dépôts relus : le dépôt de référence du registre.
// Pas de champ dépôt : le SHA d'un commit est propre à son historique, une entrée ne vaut donc que pour le dépôt visé.
const RECHECKS = `/repos/${REGISTRY.reference}/contents/scripts/optio/review-rechecks.json`;
const ATTEMPT_WINDOW_MS = 6 * 3600_000;
const b64u = (value) => Buffer.from(value).toString("base64url");

function appJwt(appId, pem) {
  const now = Math.floor(Date.now() / 1000);
  const header = b64u(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64u(JSON.stringify({ iat: now - 60, exp: now + 540, iss: appId }));
  const data = `${header}.${claims}`;
  return `${data}.${b64u(crypto.sign("sha256", Buffer.from(data), pem))}`;
}

// `token` : dépôt privé seulement (gitEnv : passé par l'environnement de git, jamais en argument).
export function fetchGit(dir, repo, shas, timeout = 120_000, token = undefined) {
  const env = gitEnv(os.tmpdir(), token);
  if (!fs.existsSync(path.join(dir, "HEAD"))) execFileSync("git", ["init", "-q", "--bare", dir], { env, timeout });
  execFileSync("git", ["-C", dir, "fetch", "-q", "--no-tags", `https://github.com/${repo}.git`, ...shas], { env, stdio: "ignore", timeout });
}

// `floor` : checks attendus ({ nom: App }) d'un dépôt sans règle serveur ; absent, les règles de la branche font foi.
// `budget` : revues restantes du passage, partagé entre les dépôts.
export async function gate({ repo, appId, pem, env, tmp, max = 3, budget = { left: max }, floor, fetchImpl = fetch, review = runReview,
  git = fetchGit, localKeys = LOCAL_REVIEW_KEYS }) {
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
  const rechecks = await api(RECHECKS, token)
    .then((file) => JSON.parse(Buffer.from(file.content, "base64").toString("utf8")))
    .then((list) => list.filter((entry) => entry?.reason && entry.evidence)).catch(() => null);
  if (!rechecks) console.error(JSON.stringify({ repo, reason: "rechecks_unreadable" }));
  const skipped = (pull, reason, detail) => done.push({ pr: pull.number, head: pull.head.sha, conclusion: null, reason, ...detail });
  // Code court seulement : jamais le message brut d'une commande ni le corps d'une réponse.
  const errorCode = (error) => [error.cause?.code, error.message].find((value) => /^\w{1,60}$/.test(value ?? "")) ?? error.name;
  const failed = (pull, error) => skipped(pull, "pull_failed", { error: errorCode(error) });
  // Règles effectives de la branche de base : configuration du serveur, hors de portée d'une PR, lisible sans
  // permission de plus (Metadata). Tous les candidats visent la branche par défaut : une lecture par passage.
  let rules;
  const serverChecks = async (branch) => {
    rules ??= api(`/repos/${repo}/rules/branches/${encodeURIComponent(branch)}?per_page=100`, token);
    const list = await rules;
    if (list.length >= 100) throw new Error("rules_incomplete");
    return list.filter((rule) => rule.type === "required_status_checks").flatMap((rule) => rule.parameters.required_status_checks);
  };
  const requiredChecks = async (branch) => {
    const wanted = (floor ? Object.entries(floor).map(([context, app]) => ({ context, integration_id: app })) : await serverChecks(branch))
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
  const pulls = await api(`/repos/${repo}/pulls?state=open&per_page=100`, token);
  const ready = (pull) => !pull.draft && pull.base.ref === pull.base.repo.default_branch;
  const fetched = (...refs) => {
    const dir = path.join(tmp, "repo.git");
    // Dépôt public (selon l'API) : aucun jeton dans Git.
    git(dir, repo, refs, undefined, pulls.some((pull) => pull.base.repo.private === true) ? token : undefined);
    return dir;
  };
  // `subjectOnly` : seul un contrôle terminé en échec compte. localReview rend ses codes de CI avant la signature :
  // un contrôle en cours ou absent masquerait un refus.
  const onlyFailed = {
    ciState: async (pull) => {
      const waiting = await ciState(pull);
      return waiting?.reason === "checks_failed" ? waiting : null;
    },
    requiredChecks,
    headRuns: async (head) => (await headRuns(head)).filter((run) => run.status === "completed"),
  };
  const judge = (pull, subjectOnly) => {
    const head = pull.head.sha;
    const get = (url) => api(`/repos/${repo}/${url}`, token);
    const noPending = (url) => get(url).then((body) => (url.startsWith(`commits/${head}/statuses`)
      ? body.map((status) => (status.context !== STATUS_CONTEXT && status.state === "pending" ? { ...status, state: "success" } : status)) : body));
    const checks = subjectOnly ? { get: noPending, ...onlyFailed } : { get, ciState, requiredChecks, headRuns };
    const gitDir = (current) => fetched(head, current.base.sha, `+refs/heads/${current.base.ref}:refs/gate/base`);
    return localReview({ ...checks, repo, pull, keys: localKeys, tmp, gitDir });
  };
  const internal = (pull) => pull.head.repo?.full_name?.toLowerCase() === repo.toLowerCase();
  // Le check vaut pour le SHA. Sans les forks : même diff, et n'importe qui pourrait sinon fermer la voie.
  const sharing = (head) => pulls.filter((pull) => pull.head.sha === head && ready(pull) && internal(pull));
  const refuse = async (pull, externalId, reason, why) => {
    await api(`/repos/${repo}/check-runs`, token, { name: GATE_CHECK, head_sha: pull.head.sha, external_id: externalId,
      status: "completed", conclusion: "failure",
      output: { title: `${GATE_CHECK}: ${reason}`, summary: `PR #${pull.number}, head ${pull.head.sha}: ${why}` } });
    done.push({ pr: pull.number, head: pull.head.sha, conclusion: "failure", reason, why });
  };
  // Une fois par tête. Un refus durable révoque (vrai) ; sans refus, une panne ne publie rien.
  const revalidated = new Set();
  const revalidate = async (head) => {
    if (revalidated.has(head)) return false;
    revalidated.add(head);
    let broken;
    for (const pull of sharing(head)) {
      try {
        const outcome = await judge(pull, true);
        if (outcome === "scope_unreadable") throw new Error(outcome);
        if (!LOCAL_KEPT.includes(outcome)) {
          await refuse(pull, STATUS_CONTEXT, "local_review_stale", outcome ?? "no_attestation");
          return true;
        }
      } catch (error) {
        broken ??= [pull, error];
      }
    }
    if (broken) skipped(broken[0], "local_review_unreadable", { error: errorCode(broken[1]) });
    return false;
  };
  // Vrai : attestation locale admise, `success` publié. Aucune place de la file ni aucun essai consommé.
  const attested = async (pull) => {
    const head = pull.head.sha;
    try {
      let outcome = await judge(pull);
      // Chaque autre PR prête sur la tête exige sa propre attestation : sinon ce succès serait aussitôt révoqué.
      if (outcome === "accepted") {
        for (const other of sharing(head)) {
          if (other.number !== pull.number && (await judge(other, true)) !== "accepted") {
            outcome = "head_shared";
            break;
          }
        }
      }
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
  for (const pull of pulls) {
    if (!ready(pull)) continue;
    // Fork : n'importe qui peut en ouvrir et faire dépenser le budget du modèle.
    if (!internal(pull)) continue;
    const head = pull.head.sha;
    // Une PR en erreur n'arrête pas le passage.
    try {
      const asked = (rechecks ?? []).filter((entry) => entry.pr === pull.number && entry.head === head).length;
      const key = asked ? `${revision}#${asked}` : revision;
      const verdicts = (await checkRuns(head, GATE_CHECK)).filter((check) => check.status === "completed");
      const model = verdicts.filter((check) => ![STATUS_CONTEXT, OVERLAP].includes(check.external_id));
      const latest = verdicts.reduce((last, check) => (check.id > last.id ? check : last), verdicts[0]);
      const green = Boolean(latest) && latest.conclusion !== "failure";
      // Un succès du modèle révoqué n'est jamais relu : seule une nouvelle tête en redonne un.
      if (!green && model.some((check) => check.conclusion !== "failure")) continue;
      // Avant le recouvrement : une attestation échue est révoquée même si git est en panne.
      if (green && latest.external_id === STATUS_CONTEXT && (await revalidate(head))) continue;
      if (green) continue;
      if (localKeys.length && (await attested(pull))) continue;
      // Liste de rechecks illisible : une première revue seulement.
      if (model.length >= MAX_VERDICTS || (!rechecks && model.length) ||
          model.some((check) => (check.external_id || "") === key)) continue;
      if (!(await ciAdmits(pull))) continue;
      const marks = await checkRuns(head, ATTEMPT_CHECK);
      // Première revue : trois essais par fenêtre. Relecture d'un refus : trois essais en tout.
      // Une marque sans date compte : le budget du modèle reste borné.
      const recent = marks.filter((mark) => (mark.external_id || "") === key && !providerDown(mark) &&
        (model.length > 0 || !(Date.parse(mark.started_at) < Date.now() - ATTEMPT_WINDOW_MS)));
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
  // Budget pris par les dépôts précédents : jamais le cas avec un seul dépôt.
  if (budget.left <= 0 && queue.length) done.push({ conclusion: null, reason: "repo_not_served", waiting: queue.length });
  for (const { pull, head, key } of queue) {
    if (budget.left <= 0) break;
    try {
      // Relu juste avant la dépense : la revue précédente peut avoir duré neuf minutes.
      const current = await api(`/repos/${repo}/pulls/${pull.number}`, token);
      if (current.state !== "open" || current.draft !== false || current.head.sha !== head || current.base.ref !== pull.base.ref) {
        skipped(pull, "pull_changed");
        continue;
      }
      if (!(await ciAdmits(pull))) continue;
      budget.left -= 1;
      const mark = await api(`/repos/${repo}/check-runs`, token, { name: ATTEMPT_CHECK, head_sha: head, external_id: key,
        status: "completed", conclusion: "neutral", output: output(head, "attempt") });
      const started = Date.now();
      const out = path.join(tmp, `record-${pull.number}.json`);
      const dir = fetched(head, pull.base.sha, `+refs/heads/${pull.base.ref}:refs/gate/base`);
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
      done.push({ pr: pull.number, head, ...result, seconds: Math.round((Date.now() - started) / 1000), usage: reviewed.usage,
        ...(reviewed.model ? { model: reviewed.model, effort: reviewed.effort, stop: reviewed.stop, turns: reviewed.turns } : {}) });
      // Fournisseur indisponible : les revues suivantes de ce passage échoueraient aussi, dans tous les dépôts.
      if (PROVIDER_DOWN.includes(result.cause)) budget.left = 0;
    } catch (error) {
      failed(pull, error);
    }
  }
  return done;
}

// Un passage sur chaque dépôt. Un dépôt absent du registre ou non activé n'est jamais appelé.
// `start` : premier dépôt servi. Au sort plutôt que selon l'heure : la durée des revues espace les passages, et un
// départ calculé sur l'heure pourrait retomber toujours sur le même dépôt.
export async function passes({ repos, registry = REGISTRY, max = 3, tmp, run = gate, start = crypto.randomInt(repos.length), ...rest }) {
  const budget = { left: max };
  const done = [];
  for (const [index, repo] of [...repos.slice(start), ...repos.slice(0, start)].entries()) {
    const policy = policyFor(repo, registry);
    if (!policy) {
      done.push({ repo, reason: "repo_not_qualified" });
      continue;
    }
    // Un dossier par dépôt : ni objet Git ni fichier de verdict partagé.
    const dir = path.join(tmp, String(index));
    fs.mkdirSync(dir);
    try {
      // Voie locale : elle juge la portée avec les scripts du dépôt relu, présents dans kube-ops seulement.
      const own = policy.protection === "none" ? { floor: policy.checks ?? {}, localKeys: [] } : {};
      done.push(...(await run({ ...rest, repo, tmp: dir, budget, ...own })).map((line) => ({ repo, ...line })));
    } catch (error) {
      done.push({ repo, reason: "repo_failed", error: /^[a-z0-9_]+$/.test(error.message) ? error.message : "gate_failed" });
    }
  }
  return done;
}

// Passage en erreur visible (code de sortie non nul), après toutes les PR.
export const passFailed = (lines) => lines.some((line) => ["repo_not_qualified", "repo_failed", "pull_failed", "checks_unreadable", "local_review_unreadable"].includes(line.reason));

async function main(env) {
  if (env.FACTORY_REVIEW_PUBLISH !== "enabled") return [{ reason: "disabled" }];
  const repos = [...new Set((env.FACTORY_REVIEW_REPO ?? "").split(",").map((name) => name.trim()).filter(Boolean))];
  if (!env.AGENTGATEWAY_URL || !env.AGENTGATEWAY_API_KEY || !repos.length) throw new Error("configuration_missing");
  const dir = env.FACTORY_REVIEW_APP_DIR || "/var/run/secrets/factory-review/github-app";
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "factory-review-gate-"));
  try {
    return await passes({ repos, appId: Number(fs.readFileSync(path.join(dir, "app-id"), "utf8").trim()),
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
