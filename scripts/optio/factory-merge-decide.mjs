// PLT-694 : décision pure du mergeur factory (primitives de pi-merge.sh), sans réseau et sans modèle.
// Entrée : un instantané lu par factory-merge.mjs. Sortie : les raisons de refus ; liste vide = mergeable.
// Les fichiers jugés sont ceux du résultat réel du merge (factory-merge-git.mjs, SHA de main épinglé), jamais de
// pulls/N/files (suit la base courante) ni du seul diff de la branche (une seule base de merge montrée).
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

// Registre des politiques (PLT-639) : une entrée par dépôt, en données (factory-merge-policy.json). Seule une entrée
// `enabled: true` et complète qualifie un dépôt ; le reste est refusé. `checks` est le plancher : exigé même si un
// ruleset est affaibli ; les règles peuvent en ajouter, jamais en retirer.
// Identifiants GitHub (App, worker, checks) : entiers strictement positifs ; 0, négatif ou flottant = policy_invalid.
const positive = (n) => Number.isInteger(n) && n > 0;
// PLT-639 (18/12/2026, décision de Paul) : extension aux autres dépôts. Champs propres à une entrée :
// - `workers` : auteurs admis, chacun avec son préfixe de branche ; à défaut `worker` + `prefix` (forme historique) ;
//   `until` (facultatif) : fin d'admission de cet auteur, instant UTC `AAAA-MM-JJTHH:MM:SSZ` (voir `expired`) ;
// - `protection` : `rulesets` (défaut, verrou `update` et rulesets lus) ou `none` (dépôt privé d'un compte gratuit ou
//   public sans ruleset : rien n'est lu, seul le plancher `checks` compte ; perte du verrou atomique, voir la doc) ;
// - `review` : `factory-review` (défaut, check de la porte exigé) ou `none` (la porte ne juge pas ce dépôt).
// `none` n'est jamais implicite : une entrée sans `factory-review` ni `review: "none"` est refusée.
export function loadRegistry(source = JSON.parse(fs.readFileSync(fileURLToPath(new URL("./factory-merge-policy.json", import.meta.url)), "utf8"))) {
  const entries = new Map();
  for (const entry of source.repos ?? []) {
    if (!/^[\w.-]+\/[\w.-]+$/.test(entry.repo ?? "") || entries.has(entry.repo.toLowerCase())) throw new Error("policy_invalid");
    const workers = entry.workers ?? (entry.worker ? [{ ...entry.worker, prefix: entry.prefix }] : []);
    if (entry.enabled === true) {
      const paths = entry.paths ?? {};
      const review = entry.review ?? "factory-review";
      const checks = Object.entries(entry.checks ?? {});
      const complete = positive(source.mergerAppId) && entry.base && Array.isArray(workers) && workers.length &&
        workers.every((w) => w?.login && positive(w.id) && typeof w.prefix === "string" && w.prefix.length > 1 && w.prefix.endsWith("/")) &&
        ["rulesets", "none"].includes(entry.protection ?? "rulesets") && ["factory-review", "none"].includes(review) &&
        checks.length && checks.every(([, id]) => positive(id)) &&
        (review === "none" ? !("factory-review" in entry.checks) : positive(entry.checks["factory-review"])) &&
        (paths.mode === "kube-ops-scope" || (paths.mode === "reserved-list" && Array.isArray(paths.reserved) &&
          paths.reserved.every((r) => typeof r === "string" && r.replace(/[/*]+/g, "") !== "") &&
          Number.isInteger(paths.maxFiles) && Number.isInteger(paths.maxLines)));
      if (!complete) throw new Error("policy_invalid");
    }
    entries.set(entry.repo.toLowerCase(), Object.freeze({ ...entry, workers, protection: entry.protection ?? "rulesets", mergerAppId: source.mergerAppId }));
  }
  return { mergerAppId: source.mergerAppId, reference: source.reference, entries };
}

export const REGISTRY = loadRegistry();
// Politique d'un dépôt qualifié ; null (absent ou non activé) = repo_not_qualified.
export const policyFor = (repo, registry = REGISTRY) => {
  const entry = registry.entries.get(String(repo).toLowerCase());
  return entry?.enabled === true ? entry : null;
};
// Politique de référence, exportée sous ce nom pour les tests historiques.
export const POLICY = policyFor(REGISTRY.reference);
const ROOT = fileURLToPath(new URL("../../", import.meta.url));
const GATE = path.join(ROOT, "scripts/optio/pr-gate.sh");
const same = (a, b) => String(a).toLowerCase() === String(b).toLowerCase();

// Documents que les agents suivent comme des consignes : tout docs/…md cité par les points d'entrée et .agents/.
function instructionDocs() {
  const skills = fs.readdirSync(path.join(ROOT, ".agents"), { recursive: true }).filter((f) => f.endsWith(".md")).map((f) => `.agents/${f}`);
  const sources = ["AGENTS.md", "CLAUDE.md", "k8s/CLAUDE.md", "website/CLAUDE.md", ...skills];
  return new Set(["docs/operations/factory-merge.md", ...sources.flatMap((source) =>
    fs.readFileSync(path.join(ROOT, source), "utf8").match(/docs\/[\w./-]+\.md/g) ?? [])].map((p) => p.toLowerCase()));
}
const INSTRUCTIONS = instructionDocs();

// PLT-982 : garde-fou de l'improver. Une PR qui modifie une skill ET un test ou une éval dans le même
// diff demande un merge humain. Chemins comparés en minuscules. Une PR est jugée seule : deux PR
// successives, l'une sur le test, l'autre sur la skill, relèvent de la revue.
const SKILL_FILE = /(^|\/)skills\//;
const TEST_FILE = /(^|\/)(tests?|evals|agents\/eval)\/|\.test\.[^/]+$/;
const touches = (files, kind) => files.some((f) => kind.test(f.filename.toLowerCase()));

// Mandat élargi (décision de Paul du 17/12/2026, mode autonome) : tout chemin non réservé. Les chemins réservés sont
// refusés par pr-gate.sh --strict (inScope) ; restent exclus ici : chemins non ASCII, fichiers cachés, MANDAT,
// consignes d'agents (AGENTS.md, CLAUDE.md et documents qu'ils citent), docs/operations/.
// `paths` : jugement des chemins de la politique du dépôt. kube-ops-scope : règles de ce dépôt (consignes d'agents,
// pr-gate.sh). reserved-list : tout chemin hors liste de chemins réservés (préfixe si « / » final, sinon nom exact).
// Socle réservé de tout mode reserved-list, non retirable par le registre : propriété du code, consignes d'agents,
// décisions, workflows et le mergeur lui-même.
function baseReserved(p) {
  const base = path.basename(p);
  return ["codeowners", ".github/codeowners", "docs/codeowners"].includes(p) || p === ".github" || p.startsWith(".github/") ||
    p.startsWith("scripts/optio/factory-merge") || /^(agents|claude)/.test(base) || p.startsWith("docs/decisions");
}
// Un segment contre un motif de segment : `*` = toute suite de caractères (jamais « / », absent d'un segment).
// Algorithme glouton linéaire avec retour au dernier `*`, sans expression régulière construite.
function segmentMatches(pattern, text) {
  let p = 0;
  let t = 0;
  let star = -1;
  let mark = 0;
  while (t < text.length) {
    if (p < pattern.length && pattern[p] !== "*" && pattern[p] === text[t]) { p += 1; t += 1; }
    else if (p < pattern.length && pattern[p] === "*") { star = p; mark = t; p += 1; }
    else if (star !== -1) { p = star + 1; mark += 1; t = mark; }
    else return false;
  }
  while (p < pattern.length && pattern[p] === "*") p += 1;
  return p === pattern.length;
}

// Chemin réservé par un motif. Segments séparés par « / » ; `*` reste dans un segment, `**` (segment entier) couvre
// zéro ou plusieurs segments ; un motif qui couvre un préfixe de segments réserve tout ce qui est dessous (répertoire).
// Casse : appelant en minuscules. Chemin ou motif vide : jamais réservé ici (le registre refuse un motif vide).
export function reservedBy(pattern, file) {
  const pat = String(pattern).replace(/^\/+|\/+$/g, "").split("/");
  const segs = String(file).split("/");
  if (pat.join("") === "" || segs.join("") === "") return false;
  const seen = new Map();
  const walk = (i, j) => {
    const key = i * (segs.length + 1) + j;
    if (seen.has(key)) return seen.get(key);
    let ok;
    if (i === pat.length) ok = j > 0;
    else if (pat[i] === "**") {
      ok = false;
      for (let k = j; k <= segs.length && !ok; k += 1) ok = walk(i + 1, k);
    } else ok = j < segs.length && segmentMatches(pat[i], segs[j]) && walk(i + 1, j + 1);
    seen.set(key, ok);
    return ok;
  };
  return walk(0, 0);
}

export function allowedPath(file, paths = { mode: "kube-ops-scope" }) {
  // ASCII, jugé avant toLowerCase : APFS confond « ſecrets.md » et « secrets.md ».
  if (!/^[A-Za-z0-9._/-]+$/.test(String(file))) return false;
  const p = String(file).toLowerCase();
  if (`/${p}`.includes("/.") || p.includes("mandat") || /^(agents|claude).*\.md$/.test(path.basename(p))) return false;
  // « infra » et « infra/ » protègent tous deux le fichier et le répertoire de ce nom. Jokers (repris des listes
  // existantes, ex. policy.yml d'agent-harness) : reservedBy.
  if (paths.mode === "reserved-list") return !baseReserved(p) && !paths.reserved.some((r) => reservedBy(r.toLowerCase(), p));
  if (paths.mode !== "kube-ops-scope") return false;
  // docs/operations/ : procédures que des agents admins exécutent.
  if (INSTRUCTIONS.has(p) || p.startsWith("docs/operations/")) return false;
  return true;
}

// Auteur sans `until` : admis sans limite. Avec `until` : admis strictement avant cet instant ; une date illisible refuse cet auteur, sans arrêter les autres. La relecture en ISO écarte les formes sans fuseau et les jours inexistants.
export function expired(worker, now) {
  if (!("until" in worker)) return false;
  const end = typeof worker.until === "string" ? Date.parse(worker.until) : NaN;
  return Number.isNaN(end) || new Date(end).toISOString().replace(".000Z", "Z") !== worker.until || !(now < end);
}

function inScope(files, paths) {
  if (paths.mode === "reserved-list") {
    return files.length <= paths.maxFiles && files.reduce((n, f) => n + f.additions + f.deletions, 0) <= paths.maxLines;
  }
  // Porte pr-gate.sh, donc pr-scope-check.sh --strict puis RBAC par contenu. Auteur et branche fixés : tout auteur du
  // registre est jugé comme une PR factory, sans revue transmise, donc sans dérogation. Le `patch` vient du merge réel ;
  // absent sur un manifeste, la porte tient le fichier pour réservé.
  // Codes de pr-gate.sh : 0 admise, 1 refusée, 2 entrée invalide. Seul 0 admet ; un arrêt par signal (null) refuse aussi.
  // RBAC : `judge_scope` de pr-gate.sh cherche `rbac_re` dans le `patch` de chaque .yaml, .yml ou .json : `kind` Role, ClusterRole, RoleBinding ou ClusterRoleBinding = 1.
  // Contrat vérifié sur la vraie porte, RBAC compris : test « contrat de pr-gate.sh --strict » ; détail : docs/operations/factory-merge.md.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "factory-merge-"));
  try {
    const [pull, list] = ["pull.json", "files.json"].map((name) => path.join(dir, name));
    fs.writeFileSync(pull, JSON.stringify({ user: { login: "factory-merge" }, head: { ref: "optio/factory-merge" } }));
    fs.writeFileSync(list, JSON.stringify(files.map(({ filename, additions, deletions, patch }) => ({ filename, additions, deletions, patch }))));
    return spawnSync("bash", [GATE, "--strict", "--pull", pull, "--files", list], { stdio: "ignore" }).status === 0;
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// Protections serveur vues par le jeton du mergeur. `rulesets` : détail de chaque ruleset cité par les règles.
function protections(rules, rulesets, policy) {
  // `protection: none` : aucun ruleset lisible (privé gratuit : 403) ni exigé ; seul le plancher du registre juge.
  if (policy.protection === "none") return { reasons: [], required: [] };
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
  for (const [context, app] of Object.entries(policy.checks)) {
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

// Branche linéaire exigée : un commit de merge fabriqué cache à la revue ce que le merge annulera dans main.
function history({ compare }) {
  const reasons = [];
  const commits = compare.commits ?? [];
  if (!commits.length || commits.length !== compare.total_commits) reasons.push("commits_unreadable");
  if (commits.some((c) => c.parents?.length !== 1)) reasons.push("merge_commit_in_branch");
  return reasons;
}

// PR retenue pour Paul par son titre, sa description, un commentaire ou une revue. Un texte ne peut que retenir, jamais libérer. Le brouillon reste la règle principale : ces motifs couvrent les consignes usuelles, pas toute formulation.
// `RESERVED` : ligne officielle (docs/operations/optio-intake.md), avec ou sans « : », en début de ligne, après une puce, une case, un numéro, un guillemet ou un symbole ; citée dans une phrase, elle ne compte pas. Variantes acceptées : « Fusion réservée », « est », sans accent, Markdown, tiret ou « : » entre les mots.
const RESERVED = /^[^\p{L}\n]{0,20}(?:\[x\][^\p{L}\n]{0,20})?(?:(?:l[ea][\s*_`]{1,9})?(?:merge|fusion)[\s*_`]{1,9}est|merge|fusion)[\s*_`:–—-]{1,9}r[ée]serv[ée]e?[\s*_`:–—-]{1,9}[àa][\s*_`:–—-]{1,9}Paul(?!\p{L})/imu;
const NO_MERGE = /(?<!\p{L})(?:ne[\s*_]{1,9}pas[\s*_]{1,9}(?:\p{L}+[\s*_]{1,9})?(?:merger|fusionner)|(?:do[\s*_-]{1,9}not|don['’]t)[\s*_-]{1,9}(?:\p{L}+[\s*_-]{1,9})?merge)(?!\p{L})/iu;
// Début de mot seulement : « recommandation » ne réserve rien.
const MANDATE = /(?<!\p{L})mandat/iu;
// Les bots citent `MANDAT` dans leurs comptes rendus (« aucun MANDAT ») : chez eux comptent « MANDAT requis », sauf après « aucun » ou « sans », et une ligne qui commence par `MANDAT`.
const BOT_MANDATE = [/^[ \t>#*_`-]*MANDAT(?!\p{L})/mu,
  /(?<!\p{L})(?<!(?<!\p{L})(?:aucun|sans)[ \t*_`]{1,9})mandat[\s*_`]{1,9}requis(?!\p{L})/iu];
// Description d'une PR de bot : une ligne ou une cellule qui dit seulement « aucun MANDAT » ou « aucun MANDAT requis » ne compte pas ; tout autre `MANDAT` y retient, comme dans tout titre.
const NO_MANDATE = /(?<=^|\|)[ \t>*_`-]{0,9}aucun[ \t*_`]{1,9}mandat(?:[ \t*_`]{1,9}requis)?[ \t*_`]{0,9}(?:\.[ \t*_`]{0,9}(?=$|\|)|(?=\||\r?\n[ \t]{0,9}(?:\r?\n|[-*] )|\s{0,9}(?![^])))/gimu;
function held(pull, reviews, events, comments) {
  // Un texte illisible retient.
  const holds = (text, mandate) => typeof text !== "string" || [RESERVED, NO_MERGE, ...mandate].some((re) => re.test(text.normalize("NFC")));
  const body = pull.body ?? "";
  if (holds(`${pull.title}\n${body}`, [])) return true;
  if (holds(`${pull.title}\n${pull.user?.type === "Bot" ? body.replace(NO_MANDATE, " ") : body}`, [MANDATE])) return true;
  // Revues : lues dans `reviews`, quel que soit leur état, et dans la chronologie (`reviewed`) ; texte souvent vide. `comments` : commentaires sur le diff, absents de la chronologie.
  return !Array.isArray(comments) || [...events.filter((e) => ["commented", "reviewed"].includes(e.event)), ...reviews.map((r) => ({ ...r, event: "reviewed" })), ...comments]
    .some(({ event, body, user }) => holds(event === "reviewed" ? body ?? "" : body, user?.type === "Bot" ? BOT_MANDATE : [MANDATE]));
}

// `now` : instant du jugement en millisecondes UTC, comparé à `until`.
export function evaluate(snapshot, policy = POLICY, now = Date.now()) {
  const { pull, main, compare, merge, reviews, events, comments, others, checks, rules, rulesets } = snapshot;
  const { reasons, required } = protections(rules, rulesets, policy);
  const no = (code) => reasons.push(code);
  if (pull.state !== "open" || pull.merged !== false) no("not_open");
  if (pull.draft !== false) no("draft");
  if (pull.base?.ref !== policy.base || !same(pull.base?.repo?.full_name, policy.repo)) no("wrong_base");
  if (!same(pull.head?.repo?.full_name, policy.repo)) no("fork");
  // Auteur admis (login et id) et branche au préfixe de CET auteur : un humain sur `optio/` n'est pas un worker.
  if (!policy.workers.some((w) => w.login === pull.user?.login && pull.head?.ref?.startsWith(w.prefix))) no("not_factory_branch");
  if (!policy.workers.some((w) => w.login === pull.user?.login && w.id === pull.user?.id)) no("not_factory_author");
  if (policy.workers.some((w) => w.login === pull.user?.login && expired(w, now))) no("author_expired");
  if (held(pull, reviews, events, comments)) no("owner_reserved");
  // « blocked » est attendu : le verrou `update` s'affiche ainsi ; GitHub applique les autres règles au merge.
  if (pull.mergeable !== true || !["clean", "blocked"].includes(pull.mergeable_state)) no("not_mergeable");
  const strict = (rules ?? []).some((r) => r.parameters?.strict_required_status_checks_policy === true);
  if (strict && compare.behind_by !== 0) no("base_behind");

  if (!/^[0-9a-f]{40}$/.test(main ?? "") || !["ahead", "diverged"].includes(compare.status)) no("compare_unexpected");
  reasons.push(...history(snapshot));
  if (!merge) no("merge_conflict");
  // Retard sur main toléré (18/12/2026, décision de Paul) : seul un conflit réel de merge-tree bloque ; le squash
  // applique la PR sur main. Les contrôles de la tête ont tourné sans les changements de main : risque accepté.
  const files = merge?.files ?? [];
  if (!files.length) no("files_missing");
  if (files.some((f) => !allowedPath(f.filename, policy.paths))) no("path_outside_mandate");
  if (files.some((f) => f.binary !== false)) no("binary_file");
  // Exécutable accepté seulement s'il l'était déjà dans main (PLT-919) : la PR ne crée ni ne rend aucun fichier
  // exécutable. Liens symboliques et sous-modules restent refusés.
  if (files.some((f) => !f.removed && f.mode !== "100644" && !(f.mode === "100755" && f.baseMode === "100755"))) no("file_mode");
  if (files.length && !inScope(files, policy.paths)) no("out_of_scope");
  if (touches(files, SKILL_FILE) && touches(files, TEST_FILE)) no("skill_and_test");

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
  // Un run annulé (concurrence : deux déclenchements sur la même tête) puis rejoué vert par la même App ne juge
  // rien. Un échec, lui, n'est jamais masqué par une autre suite. Autre PR sur la même tête (autre base) : rien
  // n'est filtré.
  const all = [...latest.values()];
  const runs = all.filter((r) => r.conclusion !== "cancelled" || others?.length !== 0 || !all.some((o) => o.id > r.id && o.name === r.name
    && o.app?.id === r.app?.id && o.status === "completed" && o.conclusion === "success"));
  const floor = Object.entries(policy.checks).map(([context, app]) => ({ context, integration_id: app }));
  for (const { context, integration_id: app } of [...floor, ...required]) {
    const mine = runs.filter((r) => r.name === context && (!app || r.app?.id === app));
    if (!mine.length || mine.some((r) => r.status !== "completed" || r.conclusion !== "success")) no(`check_not_green:${context}`);
  }
  // Le publieur ne titre « pass » que sur un verdict approve valide (factory-review-publish.mjs).
  // `review: none` : pas de check `factory-review` au plancher, donc aucun verdict à lire.
  const verdicts = runs.filter((r) => r.name === "factory-review" && r.app?.id === policy.checks["factory-review"]);
  if (policy.checks["factory-review"] && verdicts.some((r) => r.output?.title !== "factory-review: pass")) no("verdict_not_pass");
  if (runs.some((r) => r.status !== "completed" || !["success", "neutral", "skipped"].includes(r.conclusion))) no("check_failed_or_pending");
  return [...new Set(reasons)];
}
