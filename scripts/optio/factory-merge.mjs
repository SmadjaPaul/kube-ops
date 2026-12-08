#!/usr/bin/env node
// PLT-694 : mergeur déterministe des PR de la factory, sans modèle. Primitives de pi-merge.sh, verdict lu dans
// le check `factory-review` de l'App relectrice. Au moindre doute : refus. Procédure : docs/operations/factory-merge.md.
// Aucun contournement : si son App peut contourner autre chose que le verrou `update` de main, il ne merge rien.
// FACTORY_MERGE : absent ou autre = aucun appel ; dry-run = jeton en lecture seule ; enabled = merge, un par passage.
// Secret monté (FACTORY_MERGE_APP_DIR) : app-id, private-key.pem.
import crypto from "node:crypto";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const POLICY = {
  repo: "SmadjaPaul/kube-ops", base: "main", prefix: "optio/", mergerAppId: 6107916,
  worker: { login: "homelab-optio-factory[bot]", id: 361336813 },
  // Plancher : exigé même si un ruleset est affaibli. Les règles peuvent en ajouter, jamais en retirer.
  checks: { "factory-review": 6102460, "docs-required": 15368, "pr-scope-check": 15368, "v1-contract": 15368, "workflow-integrity": 15368 },
};
const SCOPE = path.join(path.dirname(fileURLToPath(import.meta.url)), "pr-scope-check.sh");
const SHA = /^[0-9a-f]{40}$/;
const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();

// Mandat : documentation seule, même liste que pi-merge.sh (relecture du 30/11). L'élargir = PR relue.
export function allowedPath(file) {
  const p = String(file).toLowerCase();
  if (`/${p}`.includes("/.") || p.includes("mandat") || /^(agents|claude).*\.md$/.test(path.basename(p))) return false;
  return p.startsWith("docs/") && p.endsWith(".md") && !p.startsWith("docs/operations/optio-") && !p.startsWith("docs/decisions");
}

function inScope(files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "factory-merge-"));
  try {
    const list = files.flatMap((f) => [{ path: f.filename, additions: f.additions, deletions: f.deletions },
      ...(f.previous_filename ? [{ path: f.previous_filename, additions: 0, deletions: 0 }] : [])]);
    fs.writeFileSync(path.join(dir, "files.json"), JSON.stringify(list));
    return spawnSync("bash", [SCOPE, "--files", path.join(dir, "files.json")], { stdio: "ignore" }).status === 0;
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// Protections serveur vues par le jeton du mergeur. `rulesets` : détail de chaque ruleset cité par les règles.
function protections(rules, rulesets) {
  const reasons = [];
  const lock = new Set(rules.filter((r) => r.type === "update").map((r) => r.ruleset_id));
  if (!lock.size) reasons.push("merge_lock_missing");
  for (const id of new Set(rules.map((r) => r.ruleset_id))) {
    const bypass = rulesets[id]?.current_user_can_bypass;
    if (!lock.has(id) && bypass !== "never") reasons.push("merger_can_bypass");
    if (lock.has(id) && bypass !== "pull_requests_only") reasons.push("merge_lock_bypass_unexpected");
    if (lock.has(id) && rules.some((r) => r.ruleset_id === id && r.type !== "update")) reasons.push("merge_lock_not_isolated");
  }
  const firm = rules.filter((r) => !lock.has(r.ruleset_id));
  for (const type of ["pull_request", "non_fast_forward"]) {
    if (!firm.some((r) => r.type === type)) reasons.push(`rule_missing:${type}`);
  }
  const required = firm.filter((r) => r.type === "required_status_checks").flatMap((r) => r.parameters.required_status_checks);
  for (const [context, app] of Object.entries(POLICY.checks)) {
    if (!required.some((c) => c.context === context && c.integration_id === app)) reasons.push(`rule_missing:${context}`);
  }
  return { reasons, required };
}

// Décision pure sur un instantané. Liste vide = mergeable.
export function evaluate({ pull, files, tree, reviews, checks, rules, rulesets, behind }) {
  const { reasons, required } = protections(rules, rulesets);
  const no = (code) => reasons.push(code);
  if (pull.state !== "open" || pull.merged !== false) no("not_open");
  if (pull.draft !== false) no("draft");
  if (pull.base?.ref !== POLICY.base || !same(pull.base?.repo?.full_name, POLICY.repo)) no("wrong_base");
  if (!same(pull.head?.repo?.full_name, POLICY.repo)) no("fork");
  if (!pull.head?.ref?.startsWith(POLICY.prefix)) no("not_factory_branch");
  if (pull.user?.login !== POLICY.worker.login || pull.user?.id !== POLICY.worker.id) no("not_factory_author");
  if (/mandat/i.test(`${pull.title}\n${pull.body ?? ""}`)) no("owner_reserved");
  // « blocked » est attendu : le verrou `update` s'affiche ainsi ; GitHub applique les autres règles au merge.
  if (pull.mergeable !== true || !["clean", "blocked"].includes(pull.mergeable_state)) no("not_mergeable");
  const strict = rules.some((r) => r.parameters?.strict_required_status_checks_policy === true);
  if (strict && behind !== 0) no("base_behind");

  if (!files.length || files.length !== pull.changed_files) no("files_incomplete");
  if (files.some((f) => !allowedPath(f.filename) || (f.previous_filename && !allowedPath(f.previous_filename)))) no("path_outside_mandate");
  if (files.some((f) => typeof f.patch !== "string")) no("patch_missing");
  const modes = new Map((tree.truncated === false ? tree.tree : []).map((e) => [e.path, `${e.type} ${e.mode}`]));
  if (files.some((f) => f.status !== "removed" && modes.get(f.filename) !== "blob 100644")) no("file_mode");
  if (files.length && !inScope(files)) no("out_of_scope");

  const last = new Map();
  for (const review of [...reviews].sort((a, b) => a.id - b.id)) {
    if (!["APPROVED", "CHANGES_REQUESTED", "DISMISSED"].includes(review.state)) continue;
    last.set(review.user?.login ?? `deleted-${review.id}`, review.state);
  }
  if ([...last.values()].includes("CHANGES_REQUESTED")) no("changes_requested");

  // Dernière exécution de chaque (App, nom) sur la tête exacte.
  const latest = new Map();
  for (const run of [...checks].sort((a, b) => a.id - b.id)) {
    if (run.head_sha === pull.head?.sha) latest.set(`${run.app?.id} ${run.name}`, run);
  }
  const floor = Object.entries(POLICY.checks).map(([context, app]) => ({ context, integration_id: app }));
  for (const { context, integration_id: app } of [...floor, ...required]) {
    const run = app ? latest.get(`${app} ${context}`) : [...latest.values()].find((r) => r.name === context);
    if (run?.status !== "completed" || run.conclusion !== "success") no(`check_not_green:${context}`);
  }
  // Le publieur ne titre « pass » que sur un verdict approve valide (factory-review-publish.mjs).
  const verdict = latest.get(`${POLICY.checks["factory-review"]} factory-review`);
  if (verdict && verdict.output?.title !== "factory-review: pass") no("verdict_not_pass");
  if ([...latest.values()].some((r) => r.status !== "completed" || !["success", "neutral", "skipped"].includes(r.conclusion))) no("check_failed_or_pending");
  return [...new Set(reasons)];
}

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
async function pages(api, url, key) {
  const all = [];
  for (let page = 1; page <= 10; page += 1) {
    const body = await api(`${url}${url.includes("?") ? "&" : "?"}per_page=100&page=${page}`);
    const items = key ? body[key] : body;
    all.push(...items);
    if (items.length < 100) {
      if (key && body.total_count !== all.length) throw new Error("list_incomplete");
      return all;
    }
  }
  throw new Error("list_too_long");
}

async function snapshot(api, number) {
  const root = `/repos/${POLICY.repo}`;
  const pull = await api(`${root}/pulls/${number}`);
  const head = pull.head.sha;
  if (!SHA.test(head)) throw new Error("head_unreadable");
  const rules = await pages(api, `${root}/rules/branches/${POLICY.base}`);
  const rulesets = {};
  for (const id of new Set(rules.map((r) => r.ruleset_id))) rulesets[id] = await api(`${root}/rulesets/${id}`);
  return {
    pull, rules, rulesets,
    files: await pages(api, `${root}/pulls/${number}/files`),
    tree: await api(`${root}/git/trees/${head}?recursive=1`),
    reviews: await pages(api, `${root}/pulls/${number}/reviews`),
    checks: await pages(api, `${root}/commits/${head}/check-runs?filter=all`, "check_runs"),
    behind: (await api(`${root}/compare/${POLICY.base}...${head}?per_page=1`)).behind_by,
  };
}

export async function run({ mode, appId, pem, fetchImpl = fetch }) {
  if (!["dry-run", "enabled"].includes(mode)) return [{ reason: "disabled" }];
  if (appId !== POLICY.mergerAppId) throw new Error("merger_app_refused");
  const now = Math.floor(Date.now() / 1000);
  const b64u = (value) => Buffer.from(value).toString("base64url");
  const data = `${b64u('{"alg":"RS256","typ":"JWT"}')}.${b64u(JSON.stringify({ iat: now - 60, exp: now + 540, iss: appId }))}`;
  const asApp = client(`${data}.${b64u(crypto.sign("sha256", Buffer.from(data), pem))}`, fetchImpl);
  const installation = await asApp(`/repos/${POLICY.repo}/installation`);
  // Une App élargie (Administration, Workflows, Checks write…) n'est plus ce mergeur.
  const expected = { contents: "write", pull_requests: "write", checks: "read", metadata: "read" };
  if (Object.entries(installation.permissions ?? {}).some(([name, level]) => expected[name] !== level)) throw new Error("merger_permissions_refused");
  const write = mode === "enabled" ? "write" : "read";
  const { token } = await asApp(`/app/installations/${installation.id}/access_tokens`, "POST", {
    repositories: [POLICY.repo.split("/")[1]], permissions: { checks: "read", contents: write, pull_requests: write },
  });
  const api = client(token, fetchImpl);
  const done = [];
  const open = await pages(api, `/repos/${POLICY.repo}/pulls?state=open&base=${POLICY.base}&sort=created&direction=asc`);
  for (const { number, user, head, draft } of open) {
    if (user?.login !== POLICY.worker.login || draft || !head?.ref?.startsWith(POLICY.prefix)) continue;
    try {
      const first = await snapshot(api, number);
      const sha = first.pull.head.sha;
      let reasons = evaluate(first);
      // Seconde lecture complète juste avant d'écrire : rien ne doit avoir changé depuis la décision.
      if (!reasons.length && mode === "enabled") {
        const again = await snapshot(api, number);
        reasons = again.pull.head.sha === sha ? evaluate(again) : ["head_moved"];
      }
      if (reasons.length || mode !== "enabled") {
        done.push({ pr: number, head: sha, decision: reasons.length ? "refuse" : "would_merge", reasons });
        continue;
      }
      // `sha` : GitHub refuse (409) si la tête a bougé. Aucun contournement des autres règles possible.
      const merged = await api(`/repos/${POLICY.repo}/pulls/${number}/merge`, "PUT", { sha, merge_method: "squash" });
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
