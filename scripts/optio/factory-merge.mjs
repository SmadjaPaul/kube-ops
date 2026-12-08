#!/usr/bin/env node
// PLT-694 : mergeur déterministe des PR factory, sans modèle. Lit GitHub, juge par factory-merge-decide.mjs,
// merge au plus une PR par passage. Au moindre doute : refus. Procédure : docs/operations/factory-merge.md.
// FACTORY_MERGE : absent ou autre = aucun appel ; dry-run = jeton en lecture seule ; enabled = merge.
// Secret monté (FACTORY_MERGE_APP_DIR) : app-id, private-key.pem.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { evaluate, POLICY } from "./factory-merge-decide.mjs";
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

const root = `/repos/${POLICY.repo}`;
const mainSha = async (api) => (await api(`${root}/git/ref/heads/${POLICY.base}`)).object.sha;

// Autres PR, ouvertes ou fermées, portant la même tête (commits/{sha}/pulls ne rend pas les fermées) : leurs refus comptent.
async function elsewhere(api, number, head) {
  const found = await api(`/search/issues?q=${encodeURIComponent(`repo:${POLICY.repo} is:pr ${head}`)}&per_page=100`);
  if (found.incomplete_results !== false || found.total_count !== found.items.length) throw new Error("list_incomplete");
  // Zéro résultat (index en retard) ne prouve rien : la PR jugée doit y être.
  if (!found.items.some((item) => item.number === number)) throw new Error("pr_not_in_search");
  const others = [];
  for (const other of found.items.filter((item) => item.number !== number)) {
    others.push({ reviews: await pages(api, `${root}/pulls/${other.number}/reviews`), events: await pages(api, `${root}/issues/${other.number}/timeline`) });
  }
  return others;
}

async function snapshot(api, number, mergeTreeImpl) {
  const pull = await api(`${root}/pulls/${number}`);
  const head = pull.head.sha;
  const main = await mainSha(api);
  if (!SHA.test(head) || !SHA.test(main)) throw new Error("head_unreadable");
  const rules = await pages(api, `${root}/rules/branches/${POLICY.base}`);
  const rulesets = {};
  for (const id of new Set(rules.map((r) => r.ruleset_id))) rulesets[id] = await api(`${root}/rulesets/${id}`);
  // SHA épinglés : changer la base de la PR ne change pas ce qui est jugé.
  const range = `${root}/compare/${main}...${head}`;
  const compare = await api(`${range}?per_page=1`);
  compare.commits = await pages(api, range, "commits", "total_commits");
  return {
    pull, main, rules, rulesets, compare,
    // Dépôt public : git lit sans jeton.
    merge: mergeTreeImpl({ remote: `https://github.com/${POLICY.repo}.git`, main, head }),
    others: await elsewhere(api, number, head),
    reviews: await pages(api, `${root}/pulls/${number}/reviews`),
    events: await pages(api, `${root}/issues/${number}/timeline`),
    checks: await pages(api, `${root}/commits/${head}/check-runs?filter=all`, "check_runs"),
  };
}

// Dernière lecture avant d'écrire : même tête, même base, même main que l'instantané jugé.
async function unchanged(api, number, judged) {
  const pull = await api(`${root}/pulls/${number}`);
  return pull.state === "open" && pull.draft === false && pull.head.sha === judged.pull.head.sha &&
    pull.base.ref === POLICY.base && pull.base.sha === judged.pull.base.sha && (await mainSha(api)) === judged.main;
}

export async function run({ mode, appId, pem, fetchImpl = fetch, mergeTreeImpl = mergeTree }) {
  if (!["dry-run", "enabled"].includes(mode)) return [{ reason: "disabled" }];
  if (appId !== POLICY.mergerAppId) throw new Error("merger_app_refused");
  const now = Math.floor(Date.now() / 1000);
  const b64u = (value) => Buffer.from(value).toString("base64url");
  const header = b64u(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64u(JSON.stringify({ iat: now - 60, exp: now + 540, iss: appId }));
  const data = `${header}.${claims}`;
  const asApp = client(`${data}.${b64u(crypto.sign("sha256", Buffer.from(data), pem))}`, fetchImpl);
  const installation = await asApp(`${root}/installation`);
  // Une App élargie (Administration, Workflows, Checks write…) n'est plus ce mergeur.
  const expected = { contents: "write", pull_requests: "write", checks: "read", metadata: "read" };
  if (Object.entries(installation.permissions ?? {}).some(([name, level]) => expected[name] !== level)) throw new Error("merger_permissions_refused");
  const write = mode === "enabled" ? "write" : "read";
  const { token } = await asApp(`/app/installations/${installation.id}/access_tokens`, "POST", {
    repositories: [POLICY.repo.split("/")[1]], permissions: { checks: "read", contents: write, pull_requests: write },
  });
  const api = client(token, fetchImpl);
  const done = [];
  const open = await pages(api, `${root}/pulls?state=open&base=${POLICY.base}&sort=created&direction=asc`);
  for (const { number, user, head, draft } of open) {
    if (user?.login !== POLICY.worker.login || draft || !head?.ref?.startsWith(POLICY.prefix)) continue;
    try {
      let judged = await snapshot(api, number, mergeTreeImpl);
      const sha = judged.pull.head.sha;
      let reasons = evaluate(judged);
      // Seconde lecture complète puis relecture de la PR juste avant d'écrire.
      if (!reasons.length && mode === "enabled") {
        judged = await snapshot(api, number, mergeTreeImpl);
        reasons = judged.pull.head.sha === sha ? evaluate(judged) : ["head_moved"];
        if (!reasons.length && !(await unchanged(api, number, judged))) reasons = ["changed_before_merge"];
      }
      if (reasons.length || mode !== "enabled") {
        done.push({ pr: number, head: sha, decision: reasons.length ? "refuse" : "would_merge", reasons });
        continue;
      }
      // `sha` : GitHub refuse (409) si la tête a bougé. Message fixé : le titre et les commits du worker
      // (trailers, [skip ci]) n'entrent pas dans main.
      const merged = await api(`${root}/pulls/${number}/merge`, "PUT", { sha, merge_method: "squash",
        commit_title: `docs(factory): PR #${number} mergée par factory-merge (PLT-694)`, commit_message: `PR #${number}, tête ${sha}.` });
      done.push({ pr: number, head: sha, decision: merged.merged === true ? "merged" : "merge_failed", reasons: [] });
      // La base a changé : les autres PR sont rejugées au passage suivant.
      break;
    } catch (error) {
      done.push({ pr: number, decision: "error", reasons: [/^[a-z0-9_]+$/.test(error.message) ? error.message : "read_failed"] });
    }
  }
  return done;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const mode = process.env.FACTORY_MERGE;
    const dir = process.env.FACTORY_MERGE_APP_DIR || "/var/run/secrets/factory-merge/github-app";
    const read = (name) => (["dry-run", "enabled"].includes(mode) ? fs.readFileSync(path.join(dir, name), "utf8").trim() : "");
    for (const line of await run({ mode, appId: Number(read("app-id")), pem: read("private-key.pem") })) console.log(JSON.stringify(line));
  } catch (error) {
    // Code court seulement : jamais le jeton, la clé ni le corps d'une réponse.
    console.error(JSON.stringify({ error: /^[a-z0-9_]+$/.test(error.message) ? error.message : "merge_run_failed" }));
    process.exitCode = 1;
  }
}
