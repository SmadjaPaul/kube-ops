#!/usr/bin/env node
// PLT-694 : mergeur déterministe des PR factory, sans modèle. Lit GitHub, juge par factory-merge-decide.mjs,
// merge au plus une PR par passage, tous dépôts confondus. Un moteur, une politique par dépôt (factory-merge-policy.json). Au moindre doute : refus. Procédure : docs/operations/factory-merge.md.
// FACTORY_MERGE : absent ou autre = aucun appel ; dry-run = jeton en lecture seule ; enabled = merge.
// Secret monté (FACTORY_MERGE_APP_DIR) : app-id, private-key.pem.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";
import { evaluate, expired, policyFor, POLICY, REGISTRY } from "./factory-merge-decide.mjs";
import { mergeTree } from "./factory-merge-git.mjs";

export { POLICY };
const SHA = /^[0-9a-f]{40}$/;

function client(token, fetchImpl) {
  return async (url, method = "GET", body) => {
    const response = await fetchImpl(`https://api.github.com${url}`, {
      method, body: body && JSON.stringify(body), redirect: "error", signal: AbortSignal.timeout(30_000),
      headers: { authorization: `Bearer ${token}`, accept: "application/vnd.github+json", "x-github-api-version": "2022-11-28" },
    });
    if (!response.ok) throw new Error(`http_${response.status}`);
    return response.json();
  };
}

// Toutes les pages ou échec : une liste tronquée ne prouve rien.
async function pages(api, url, key, total = "total_count") {
  const all = [];
  for (let page = 1; page <= 10; page += 1) {
    const body = await api(`${url}${url.includes("?") ? "&" : "?"}per_page=100&page=${page}`);
    const items = key ? body[key] : body;
    all.push(...items);
    if (items.length < 100) {
      if (key && body[total] !== all.length) throw new Error("list_incomplete");
      return all;
    }
  }
  throw new Error("list_too_long");
}

const mainSha = async (api, { root, policy }) => (await api(`${root}/git/ref/heads/${policy.base}`)).object.sha;

// Corrélation ticket Linear : seul le motif est repris, jamais le texte du worker.
export const ticketOf = (...texts) => texts.map((t) => String(t ?? "").match(/(?<![A-Za-z0-9])(?:PLT|PRD)-\d+(?!\d)/)?.[0]).find(Boolean) ?? null;

// Message de merge fixé : champs de trace en trailers, aucun texte du worker.
// `worker` : login de l'auteur admis (déjà vérifié par evaluate), par défaut le premier worker du dépôt.
export function mergeMessage(policy, number, sha, ticket, worker = policy.workers[0].login) {
  const trailers = ["Merged-By-Agent: factory-merge", `Worker: ${worker}`, `PR: ${policy.repo}#${number}`, `Head: ${sha}`, ...(ticket ? [`Ticket: ${ticket}`] : [])];
  return `PR #${number}, tête ${sha}.\n\n${trailers.join("\n")}`;
}

// Autres PR, ouvertes ou fermées, portant la même tête (commits/{sha}/pulls ne rend pas les fermées) : leurs refus comptent.
async function elsewhere(api, ctx, number, head) {
  const { root, policy } = ctx;
  const found = await api(`/search/issues?q=${encodeURIComponent(`repo:${policy.repo} is:pr ${head}`)}&per_page=100`);
  if (found.incomplete_results !== false || found.total_count !== found.items.length) throw new Error("list_incomplete");
  // Zéro résultat (index en retard) ne prouve rien : la PR jugée doit y être.
  if (!found.items.some((item) => item.number === number)) throw new Error("pr_not_in_search");
  const others = [];
  for (const other of found.items.filter((item) => item.number !== number)) {
    others.push({ reviews: await pages(api, `${root}/pulls/${other.number}/reviews`), events: await pages(api, `${root}/issues/${other.number}/timeline`) });
  }
  return others;
}

async function snapshot(api, ctx, number, mergeTreeImpl) {
  const { root, policy } = ctx;
  const pull = await api(`${root}/pulls/${number}`);
  const head = pull.head.sha;
  const main = await mainSha(api, ctx);
  if (!SHA.test(head) || !SHA.test(main)) throw new Error("head_unreadable");
  // `protection: none` : rien à lire (un dépôt privé d'un compte gratuit répond 403) ; le plancher seul juge.
  const rules = policy.protection === "none" ? [] : await pages(api, `${root}/rules/branches/${policy.base}`);
  const rulesets = {};
  for (const id of new Set(rules.map((r) => r.ruleset_id))) rulesets[id] = await api(`${root}/rulesets/${id}`);
  // SHA épinglés : changer la base de la PR ne change pas ce qui est jugé.
  const range = `${root}/compare/${main}...${head}`;
  const compare = await api(`${range}?per_page=1`);
  compare.commits = await pages(api, range, "commits", "total_commits");
  return {
    pull, main, rules, rulesets, compare,
    // Dépôt public : git lit sans jeton. Dépôt privé (selon l'API, jamais le registre) : jeton d'installation du
    // dépôt, passé à git par l'environnement seulement (factory-merge-git.mjs), jamais journalisé.
    merge: mergeTreeImpl({ remote: `https://github.com/${policy.repo}.git`, main, head,
      ...(pull.base?.repo?.private === true ? { token: ctx.token } : {}) }),
    others: await elsewhere(api, ctx, number, head),
    reviews: await pages(api, `${root}/pulls/${number}/reviews`),
    events: await pages(api, `${root}/issues/${number}/timeline`),
    comments: await pages(api, `${root}/pulls/${number}/comments`),
    checks: await pages(api, `${root}/commits/${head}/check-runs?filter=all`, "check_runs"),
  };
}

// Dernière lecture avant d'écrire : même tête, même base, même main que l'instantané jugé, et rien de neuf dans ce qui peut retenir la PR. Tout écart refuse : la PR est rejugée au passage suivant.
async function unchanged(api, ctx, number, judged) {
  const { root, policy } = ctx;
  const [pull, main, reviews, events, comments, checks] = await Promise.all([
    api(`${root}/pulls/${number}`), mainSha(api, ctx), pages(api, `${root}/pulls/${number}/reviews`),
    pages(api, `${root}/issues/${number}/timeline`), pages(api, `${root}/pulls/${number}/comments`),
    pages(api, `${root}/commits/${judged.pull.head.sha}/check-runs?filter=all`, "check_runs"),
  ]);
  const holds = (s) => [s.pull.title, s.pull.body, s.reviews, s.events, s.comments, s.checks];
  return isDeepStrictEqual(holds({ pull, reviews, events, comments, checks }), holds(judged)) && pull.state === "open" && pull.draft === false && pull.head.sha === judged.pull.head.sha &&
    pull.base.ref === policy.base && pull.base.sha === judged.pull.base.sha && main === judged.main;
}

// Ligne de trace par décision : de quoi corréler ticket Linear, agent, job, PR et commit fusionné. Un champ lu chez le
// worker (branche, titre) n'est qu'enregistré ici ; seul le motif de ticket sert ailleurs.
const trace = (policy, number, pull, rest) => ({
  repo: policy.repo, pr: number, head: pull?.head?.sha ?? null, merge_sha: null, worker: pull?.user?.login ?? null,
  branch: pull?.head?.ref ?? null, ticket: ticketOf(pull?.head?.ref, pull?.title), ...rest, ts: new Date().toISOString(),
});

// Relit la PR après le merge : fusionnée, et son commit de merge est celui que l'API a renvoyé.
async function postMerge(api, { root }, number, mergeSha) {
  try {
    const after = await api(`${root}/pulls/${number}`);
    return after.merged === true && SHA.test(mergeSha ?? "") && after.merge_commit_sha === mergeSha ? "PASS" : "FAIL";
  } catch {
    return "FAIL";
  }
}

// Une App, un jeton limité au dépôt, une passe sur ses PR. Retourne { done, merged } (merged : une PR mergée, stop).
async function passOn(policy, { mode, appId, asApp, fetchImpl, mergeTreeImpl, clock }) {
  const ctx = { policy, root: `/repos/${policy.repo}` };
  const { root } = ctx;
  let installation;
  try {
    installation = await asApp(`${root}/installation`);
  } catch (error) {
    if (error.message === "http_404") return { done: [trace(policy, null, null, { decision: "refuse", reasons: ["app_not_installed"] })] };
    throw error;
  }
  // Une App élargie (Administration, Workflows, Checks write…) n'est plus ce mergeur.
  const expected = { contents: "write", pull_requests: "write", checks: "read", metadata: "read" };
  if (Object.entries(installation.permissions ?? {}).some(([name, level]) => expected[name] !== level)) throw new Error("merger_permissions_refused");
  const write = mode === "enabled" ? "write" : "read";
  const { token } = await asApp(`/app/installations/${installation.id}/access_tokens`, "POST", {
    repositories: [policy.repo.split("/")[1]], permissions: { checks: "read", contents: write, pull_requests: write },
  });
  const api = client(token, fetchImpl);
  ctx.token = token;
  const done = [];
  const open = await pages(api, `${root}/pulls?state=open&base=${policy.base}&sort=created&direction=asc`);
  for (const { number, user, head, draft } of open) {
    let attempted = false;
    if (draft || !policy.workers.some((w) => w.login === user?.login && head?.ref?.startsWith(w.prefix))) continue;
    let judged;
    try {
      judged = await snapshot(api, ctx, number, mergeTreeImpl);
      const sha = judged.pull.head.sha;
      let reasons = evaluate(judged, policy, clock());
      // Seconde lecture complète puis relecture de la PR juste avant d'écrire.
      if (!reasons.length && mode === "enabled") {
        judged = await snapshot(api, ctx, number, mergeTreeImpl);
        reasons = judged.pull.head.sha === sha ? evaluate(judged, policy, clock()) : ["head_moved"];
        if (!reasons.length && !(await unchanged(api, ctx, number, judged))) reasons = ["changed_before_merge"];
        if (!reasons.length && policy.workers.some((w) => w.login === judged.pull.user.login && expired(w, clock()))) reasons = ["author_expired"]; // `until` relu après la dernière lecture, juste avant le PUT
      }
      if (reasons.length || mode !== "enabled") {
        done.push(trace(policy, number, judged.pull, { decision: reasons.length ? "refuse" : "would_merge", reasons }));
        continue;
      }
      // `sha` : GitHub refuse (409) si la tête a bougé. Titre et message fixés : le texte et les commits du worker
      // (trailers, [skip ci]) n'entrent pas dans main.
      const ticket = ticketOf(judged.pull.head.ref, judged.pull.title);
      attempted = true;
      const merged = await api(`${root}/pulls/${number}/merge`, "PUT", { sha, merge_method: "squash",
        commit_title: `docs(factory): PR #${number} mergée par factory-merge (PLT-694)`, commit_message: mergeMessage(policy, number, sha, ticket, judged.pull.user.login) });
      const mergeSha = SHA.test(merged.sha ?? "") ? merged.sha : null;
      done.push(trace(policy, number, judged.pull, { decision: merged.merged === true ? "merged" : "merge_failed", reasons: [],
        merge_sha: mergeSha, post_merge: merged.merged === true ? await postMerge(api, ctx, number, mergeSha) : "FAIL" }));
      // La base a changé : les autres PR sont rejugées au passage suivant.
      return { done, merged: true };
    } catch (error) {
      done.push(trace(policy, number, judged?.pull, { decision: "error", reasons: [/^[a-z0-9_]+$/.test(error.message) ? error.message : "read_failed"] }));
      // Un PUT de merge tenté (échec, exception ou délai) : l'état de la base est incertain, jamais deux PUT par passage.
      if (attempted) return { done, merged: true };
    }
  }
  return { done };
}

// `repos` : dépôts demandés (sinon tous les dépôts activés). Un dépôt absent du registre ou non activé est refusé
// sans aucun appel. Au plus une PR mergée par passage, tous dépôts confondus.
export async function run({ mode, appId, pem, fetchImpl = fetch, mergeTreeImpl = mergeTree, registry = REGISTRY, repos, clock = Date.now }) {
  if (!["dry-run", "enabled"].includes(mode)) return [{ reason: "disabled" }];
  if (appId !== registry.mergerAppId) throw new Error("merger_app_refused");
  const done = [];
  const targets = [];
  for (const name of repos ?? [...registry.entries.values()].filter((e) => e.enabled === true).map((e) => e.repo)) {
    const policy = policyFor(name, registry);
    if (policy) targets.push(policy);
    else done.push({ repo: name, pr: null, decision: "refuse", reasons: ["repo_not_qualified"], ts: new Date().toISOString() });
  }
  if (!targets.length) return done;
  const now = Math.floor(Date.now() / 1000);
  const b64u = (value) => Buffer.from(value).toString("base64url");
  const header = b64u(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64u(JSON.stringify({ iat: now - 60, exp: now + 540, iss: appId }));
  const data = `${header}.${claims}`;
  const asApp = client(`${data}.${b64u(crypto.sign("sha256", Buffer.from(data), pem))}`, fetchImpl);
  for (const policy of targets) {
    let result;
    try {
      result = await passOn(policy, { mode, appId, asApp, fetchImpl, mergeTreeImpl, clock });
    } catch (error) {
      // Erreur fatale d'un dépôt : journalisée, les autres dépôts continuent, les lignes déjà produites sont conservées.
      done.push(trace(policy, null, null, { decision: "error", reasons: [/^[a-z0-9_]+$/.test(error.message) ? error.message : "repo_pass_failed"] }));
      continue;
    }
    done.push(...result.done);
    if (result.merged) break;
  }
  return done;
}

// Sortie non nulle : post-merge en échec, erreur fatale d'un dépôt, ou App absente d'un dépôt activé (ancien http_404).
export const failedLine = (line) => line.post_merge === "FAIL" || (line.decision === "error" && line.pr === null) || line.reasons?.includes("app_not_installed") === true;

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const mode = process.env.FACTORY_MERGE;
    const dir = process.env.FACTORY_MERGE_APP_DIR || "/var/run/secrets/factory-merge/github-app";
    const read = (name) => (["dry-run", "enabled"].includes(mode) ? fs.readFileSync(path.join(dir, name), "utf8").trim() : "");
    // FACTORY_MERGE_REPOS (liste séparée par des virgules) : dépôts demandés ; absent = tous les dépôts activés.
    const repos = process.env.FACTORY_MERGE_REPOS ? process.env.FACTORY_MERGE_REPOS.split(",").map((r) => r.trim()).filter(Boolean) : undefined;
    for (const line of await run({ mode, appId: Number(read("app-id")), pem: read("private-key.pem"), repos })) {
      console.log(JSON.stringify(line));
      if (failedLine(line)) process.exitCode = 1;
    }
  } catch (error) {
    // Code court seulement : jamais le jeton, la clé ni le corps d'une réponse.
    console.error(JSON.stringify({ error: /^[a-z0-9_]+$/.test(error.message) ? error.message : "merge_run_failed" }));
    process.exitCode = 1;
  }
}
