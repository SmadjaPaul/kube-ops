// PRD-180 — CV personnalisé préparé en local depuis le profil maître.
// Usage : node generate-cv.mjs generate|export --input <profil.json> --offer <offre> — rien n'est inventé, rien n'est écrasé, aucune connexion.

import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { parseArgs } from "node:util";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));

// Sections du CV, dans l'ordre de lecture ATS.
const BLOCKS = [
  ["facts", "EXPERIENCE"],
  ["projects", "PROJETS"],
  ["skills", "COMPETENCES"],
  ["education", "FORMATION"],
];

export function normalize(value) {
  const text = String(value ?? "")
    .toLowerCase()
    .normalize("NFD");
  return text
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/[^\w]+/g, " ")
    .trim();
}

/** "full" : tous les mots de l'exigence sont là ; "partial" : une partie. */
export function matchStatus(requirement, text) {
  const need = [...new Set(normalize(requirement).split(" ").filter(Boolean))];
  const have = new Set(normalize(text).split(" ").filter(Boolean));
  const hits = need.filter((token) => have.has(token)).length;
  if (!need.length) return "none";
  return hits === need.length ? "full" : hits > 0 ? "partial" : "none";
}

export function hash(value) {
  return crypto.createHash("sha256").update(value).digest("hex");
}

/** Empreinte du contenu visible : le texte du CV, pas sa mise en forme. */
export function contentOf(cv) {
  const head = [cv?.name, cv?.headline, cv?.links];
  return JSON.stringify([...head, ...BLOCKS.map(([key]) => cv?.[key])]);
}

/** Adapte le profil maître à l'offre : sélection en correspondance, écarts
 * signalés. Une exigence non couverte devient un écart, jamais une ligne de CV. */
export function buildTailoredCv(input, offerId) {
  const profile = input.profile ?? {};
  const offer = (input.offers ?? []).find((entry) => entry.id === offerId);
  if (!offer) throw new Error(`offre inconnue : ${offerId}`);
  const needs = offer.requirements ?? [];
  const skills = profile.skills ?? [];
  const exp = profile.experience ?? [];
  const projects = profile.projects ?? [];
  const ptext = (project) => `${project.title ?? ""} ${project.summary ?? ""}`;
  const items = [...exp.map((f) => f.fact ?? ""), ...projects.map(ptext)];
  const sources = [...skills, ...items];

  const gaps = [];
  for (const need of needs) {
    const hits = sources.map((text) => matchStatus(need, text));
    let level = "absente";
    if (hits.includes("partial")) level = "partielle";
    if (hits.includes("full")) level = "couverte";
    if (level !== "couverte") gaps.push({ requirement: need, level });
  }

  const relevant = (text) =>
    needs.some((need) => matchStatus(need, text) !== "none");
  const selectedFacts = exp.filter((fact) => relevant(fact.fact ?? ""));
  const selectedProjects = projects.filter((p) => relevant(ptext(p)));

  const cv = {
    offer: { id: offer.id, title: offer.title ?? "" },
    name: profile.name ?? "",
    headline: profile.headline ?? "",
    links: (profile.links ?? []).map((link) => link.url ?? ""),
    facts: selectedFacts.map((fact) => fact.fact ?? ""),
    projects: selectedProjects.flatMap((p) => [p.title ?? "", p.summary ?? ""]),
    skills,
    education: (profile.education ?? []).map((entry) => entry.label ?? ""),
    gaps,
    revision: 0,
  };
  cv.contentHash = hash(contentOf(cv));
  return cv;
}

/** Vue texte du CV : une colonne, ordre de lecture stable, liens en clair. */
export function renderAtsText(cv) {
  const lines = [cv.name, cv.headline, ...cv.links].filter(Boolean);
  for (const [key, heading] of BLOCKS) {
    if (cv[key]?.length) lines.push("", heading, ...cv[key]);
  }
  return `${lines.join("\n").trim()}\n`;
}

/** Contrôles de l'export : texte non vide, ordre de lecture des sections, liens
 * https et uniques. L'empreinte atteste l'intégrité du document exporté. */
export function validateExport(cv, text) {
  const problems = [];
  const lines = text.split("\n").map((line) => line.trim());
  if (!text.trim()) problems.push("texte vide");
  let cursor = -1;
  for (const [, heading] of BLOCKS) {
    const index = lines.indexOf(heading);
    if (index === -1) continue;
    if (index < cursor) problems.push(`ordre de lecture : ${heading}`);
    cursor = index;
  }
  const links = cv.links ?? [];
  const insecure = links.filter((link) => !link.startsWith("https://"));
  for (const link of insecure) problems.push(`lien non sécurisé : ${link}`);
  if (new Set(links).size !== links.length) problems.push("lien dupliqué");
  return { ok: problems.length === 0, problems };
}

// L'identifiant d'offre devient un nom de fichier : rien hors de private/.
function safeOfferId(id) {
  if (/^[A-Za-z0-9_-]+$/.test(id ?? "")) return id;
  throw new Error("identifiant d'offre refusé");
}

// Un CV contient des données personnelles : accès au seul propriétaire. Le
// chmod corrige aussi un dossier ou un fichier créé avant avec d'autres modes.
function privateDir(directory) {
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  fs.chmodSync(directory, 0o700);
}

function writePrivate(file, content) {
  fs.writeFileSync(file, content, { mode: 0o600 });
  fs.chmodSync(file, 0o600);
}

/** Exporte la version approuvée : texte ATS, rapport de contrôles, empreinte. */
export function exportDraft(store, cv) {
  const offerId = safeOfferId(cv.offer.id);
  const text = renderAtsText(cv);
  const checks = validateExport(cv, text);
  if (!checks.ok) return { status: "rejected", problems: checks.problems };
  const sha256 = hash(text);
  const directory = path.join(store, "exports");
  privateDir(directory);
  const file = path.join(directory, `${offerId}.${sha256.slice(0, 8)}.txt`);
  writePrivate(file, text);
  const report = { offer: cv.offer.id, revision: cv.revision, sha256, checks };
  const reportFile = path.join(directory, `${offerId}.report.json`);
  writePrivate(reportFile, `${JSON.stringify(report, null, 2)}\n`);
  return { status: "exported", exportPath: file, sha256, checks };
}

const draftPath = (store, offerId) =>
  path.join(store, "drafts", safeOfferId(offerId), "draft.json");

/** Écrit le brouillon. Si la version précédente a été modifiée à la main, elle
 * n'est pas écrasée : la proposition part dans `candidate.json`, décision requise. */
export function saveDraft(store, cv) {
  const target = draftPath(store, cv.offer.id);
  privateDir(path.dirname(target));
  const existing = fs.existsSync(target)
    ? JSON.parse(fs.readFileSync(target, "utf8"))
    : null;
  const rev = (existing?.revision ?? 0) + 1;
  const next = { ...cv, revision: rev };
  next.contentHash = hash(contentOf(next));
  if (existing && existing.contentHash !== hash(contentOf(existing))) {
    const candidate = path.join(path.dirname(target), "candidate.json");
    writePrivate(candidate, `${JSON.stringify(next, null, 2)}\n`);
    return { status: "conflict", draft: target, candidate, revision: rev };
  }
  const editLink = pathToFileURL(target).href;
  writePrivate(target, `${JSON.stringify(next, null, 2)}\n`);
  return { status: "written", draft: target, editLink, revision: rev };
}

function run(argv) {
  const text = { type: "string" };
  const { values, positionals } = parseArgs({
    args: argv,
    options: { input: text, offer: text, store: text },
    allowPositionals: true,
  });
  const store = path.resolve(values.store ?? path.join(HERE, "private"));
  const command = positionals[0];
  if (command === "generate") {
    const file = path.resolve(values.input);
    const input = JSON.parse(fs.readFileSync(file, "utf8"));
    const cv = buildTailoredCv(input, values.offer);
    const result = saveDraft(store, cv);
    console.log(JSON.stringify({ ...result, gaps: cv.gaps }, null, 2));
    return result.status === "conflict" ? 3 : 0;
  }
  if (command === "export") {
    const file = draftPath(store, values.offer);
    const result = exportDraft(
      store,
      JSON.parse(fs.readFileSync(file, "utf8")),
    );
    console.log(JSON.stringify(result, null, 2));
    return result.status === "exported" ? 0 : 4;
  }
  throw new Error(`commande inconnue : ${command}`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  try {
    process.exitCode = run(process.argv.slice(2));
  } catch (error) {
    console.error(String(error.message ?? error));
    process.exitCode = 2;
  }
}
