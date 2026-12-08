// PLT-694 : décision pure du mergeur factory (primitives de pi-merge.sh), sans réseau et sans modèle.
// Entrée : un instantané lu par factory-merge.mjs. Sortie : les raisons de refus ; liste vide = mergeable.
// Les fichiers jugés sont ceux du résultat réel du merge, compare(SHA de main...commit de test), jamais de
// pulls/N/files (suit la base courante) ni du seul diff de la branche (une seule base de merge montrée).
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
// GitHub rend 300 fichiers au plus sur compare : à cette taille, la liste ne prouve plus rien.
const COMPARE_FILE_LIMIT = 300;
const ROOT = fileURLToPath(new URL("../../", import.meta.url));
const SCOPE = path.join(ROOT, "scripts/optio/pr-scope-check.sh");
const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();

// Documents que les agents suivent comme des consignes : tout docs/…md cité par les points d'entrée et .agents/.
function instructionDocs() {
  const skills = fs.readdirSync(path.join(ROOT, ".agents"), { recursive: true }).filter((f) => f.endsWith(".md")).map((f) => `.agents/${f}`);
  const sources = ["AGENTS.md", "CLAUDE.md", "k8s/CLAUDE.md", "website/CLAUDE.md", ...skills];
  return new Set(["docs/operations/factory-merge.md", ...sources.flatMap((source) =>
    fs.readFileSync(path.join(ROOT, source), "utf8").match(/docs\/[\w./-]+\.md/g) ?? [])].map((p) => p.toLowerCase()));
}
const INSTRUCTIONS = instructionDocs();

// Mandat : documentation seule (liste de pi-merge.sh, relecture du 30/11), hors consignes. L'élargir = PR relue.
export function allowedPath(file) {
  const p = String(file).toLowerCase();
  if (`/${p}`.includes("/.") || p.includes("mandat") || /^(agents|claude).*\.md$/.test(path.basename(p))) return false;
  if (INSTRUCTIONS.has(p) || p.startsWith("docs/runbooks/")) return false;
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

// Demande de changement non levée. Seul un humain peut en écarter une : écartée par une App ou un bot
// (le worker a Pull requests en écriture), ou sans trace de qui l'a écartée, elle bloque toujours.
function changesRequested(reviews, events) {
  const last = new Map();
  for (const review of [...reviews].sort((a, b) => a.id - b.id)) {
    const who = review.user?.login ?? `deleted-${review.id}`;
    if (["APPROVED", "CHANGES_REQUESTED"].includes(review.state)) last.set(who, review.state);
    if (review.state !== "DISMISSED") continue;
    const event = events.find((e) => e.event === "review_dismissed" && e.dismissed_review?.review_id === review.id);
    // Une approbation écartée ne change rien : le refus antérieur du même relecteur reste.
    if (event?.dismissed_review.state === "approved") continue;
    if (event?.actor?.type === "User") last.delete(who);
    else last.set(who, "CHANGES_REQUESTED");
  }
  return [...last.values()].includes("CHANGES_REQUESTED");
}

// Historique de la branche (linéaire exigé) et commit de test de GitHub (parents : main jugé et tête, rien d'autre).
function mergeResult({ pull, main, compare, merge }) {
  const reasons = [];
  const commits = compare.commits ?? [];
  if (!commits.length || commits.length !== compare.total_commits) reasons.push("commits_unreadable");
  if (commits.some((c) => c.parents?.length !== 1)) reasons.push("merge_commit_in_branch");
  const parents = merge?.parents?.map((p) => p.sha) ?? [];
  if (parents.length !== 2 || !parents.includes(main) || !parents.includes(pull.head?.sha) || merge.compare?.status !== "ahead") {
    reasons.push("merge_result_unproven");
  }
  return reasons;
}

export function evaluate(snapshot) {
  const { pull, main, compare, merge, tree, reviews, events, others, checks, rules, rulesets } = snapshot;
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
  if (strict && compare.behind_by !== 0) no("base_behind");

  if (!/^[0-9a-f]{40}$/.test(main ?? "") || !["ahead", "diverged"].includes(compare.status)) no("compare_unexpected");
  reasons.push(...mergeResult(snapshot));
  const files = merge?.compare?.files ?? [];
  if (!files.length) no("files_missing");
  if (files.length >= COMPARE_FILE_LIMIT) no("compare_truncated");
  if (files.some((f) => !allowedPath(f.filename) || (f.previous_filename && !allowedPath(f.previous_filename)))) no("path_outside_mandate");
  if (files.some((f) => typeof f.patch !== "string")) no("patch_missing");
  const modes = new Map((tree.truncated === false ? tree.tree : []).map((e) => [e.path, `${e.type} ${e.mode}`]));
  if (files.some((f) => f.status !== "removed" && modes.get(f.filename) !== "blob 100644")) no("file_mode");
  if (files.length && !inScope(files)) no("out_of_scope");

  if (changesRequested(reviews, events)) no("changes_requested");
  // Fermer la PR refusée et rouvrir la même tête ne lève pas la demande.
  if (!others || others.some((o) => changesRequested(o.reviews, o.events))) no("changes_requested_elsewhere");
  // Base changée : les checks exigés ont pu tourner contre une autre base que main.
  if (events.some((e) => ["base_ref_changed", "automatic_base_change_succeeded"].includes(e.event))) no("base_changed");

  // Dernière exécution par (App, nom, suite) sur la tête : une relance dans sa suite remplace, une autre suite
  // (autre PR sur le même SHA, autre déclenchement) ne masque jamais un échec.
  const latest = new Map();
  for (const run of [...checks].sort((a, b) => a.id - b.id)) {
    if (run.head_sha === pull.head?.sha) latest.set(`${run.app?.id} ${run.name} ${run.check_suite?.id ?? `run-${run.id}`}`, run);
  }
  const runs = [...latest.values()];
  const floor = Object.entries(POLICY.checks).map(([context, app]) => ({ context, integration_id: app }));
  for (const { context, integration_id: app } of [...floor, ...required]) {
    const mine = runs.filter((r) => r.name === context && (!app || r.app?.id === app));
    if (!mine.length || mine.some((r) => r.status !== "completed" || r.conclusion !== "success")) no(`check_not_green:${context}`);
  }
  // Le publieur ne titre « pass » que sur un verdict approve valide (factory-review-publish.mjs).
  const verdicts = runs.filter((r) => r.name === "factory-review" && r.app?.id === POLICY.checks["factory-review"]);
  if (verdicts.some((r) => r.output?.title !== "factory-review: pass")) no("verdict_not_pass");
  if (runs.some((r) => r.status !== "completed" || !["success", "neutral", "skipped"].includes(r.conclusion))) no("check_failed_or_pending");
  return [...new Set(reasons)];
}
