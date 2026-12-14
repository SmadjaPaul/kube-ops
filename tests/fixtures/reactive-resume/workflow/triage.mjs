// PRD-179 — Tri des offres et registre durable des décisions.
// Module local, sans réseau : il déduplique, classe et justifie les offres,
// puis mémorise les décisions dans un registre JSON hors Git. Rien n'est
// envoyé ni généré : seules les offres retenues restent candidates.
// apply(registre, { user, offerId, decision }) → retenir, ignorer, reporter
// apply(registre, { user, company, decision: "exclude_company" }) → exclure
// apply(registre, { user, company, decision: "revoke_exclusion" }) → révoquer
// Un refus ponctuel porte sur l'offre : il n'exclut pas l'entreprise.

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const OFFER_DECISIONS = ["retain", "ignore", "defer"];
export const COMPANY_DECISIONS = ["exclude_company", "revoke_exclusion"];

export const CRITERIA = {
  skills: [3, "compétence du profil citée"],
  experience: [2, "expérience du profil citée"],
  contract: [2, "contrat préféré"],
  location: [2, "lieu préféré"],
  workMode: [1, "organisation préférée"],
};

const HERE = path.dirname(fileURLToPath(import.meta.url));
// Casse et espaces ne distinguent ni deux entreprises ni deux exigences.
const norm = (value) =>
  `${value ?? ""}`.toLowerCase().replace(/\s+/g, " ").trim();

// Une exigence est couverte quand le profil la contient, sinon elle est incertaine.
const matchRequirement = (requirement, profile) => {
  const text = norm(requirement);
  const skill = (profile.skills ?? []).find((s) => text.includes(norm(s)));
  if (skill) return { kind: "skills", label: skill };
  const facts = profile.experience ?? [];
  const fact = facts.find((f) => norm(f.fact).includes(text));
  if (fact) return { kind: "experience", label: fact.id };
  return null;
};

const scoreOffer = (offer, profile, prefs) => {
  const reasons = [];
  const gaps = [];
  let score = 0;
  const add = (id, value) => {
    score += CRITERIA[id][0];
    reasons.push(`${CRITERIA[id][1]} : ${value}`);
  };
  const miss = (label, value) => gaps.push(`${label} : ${value ?? "inconnu"}`);

  // Une exigence vide ne compte pas ; une exigence répétée compte une fois.
  const requirements = new Map(
    (offer.requirements ?? []).map((item) => [norm(item), item]),
  );
  requirements.delete("");
  for (const requirement of requirements.values()) {
    const match = matchRequirement(requirement, profile);
    if (!match) {
      miss("exigence sans lien connu", requirement);
      continue;
    }
    const value =
      match.kind === "skills" ? requirement : `${requirement} (${match.label})`;
    add(match.kind, value);
  }

  const wanted = [
    ["contract", prefs.preferredContracts ?? [], "contrat hors préférences"],
    ["location", prefs.preferredLocations ?? [], "lieu hors préférences"],
    ["workMode", [norm(prefs.workMode ?? "")], "organisation hors préférences"],
  ];
  for (const [id, values, label] of wanted) {
    const value = norm(offer[id] ?? "");
    const hit = values.some((item) => norm(item).includes(value) && value);
    if (hit) add(id, offer[id]);
    else miss(label, offer[id]);
  }

  if (!offer.date) gaps.push("date de publication absente");
  if (!reasons.length) reasons.push("aucun critère du profil ne correspond");
  return { ...offer, score, reasons, uncertainties: gaps };
};

// Même source, ou même entreprise et même poste : l'offre est déjà connue.
export const dedupe = (offers) => {
  const seen = new Map();
  const kept = [];
  const duplicates = [];
  for (const offer of offers) {
    const source = norm(offer.source).replace(/\/+$/, "");
    const company = norm(offer.company);
    const title = norm(offer.title);
    const keys = [];
    if (source) keys.push(`source|${source}`);
    if (company && title) keys.push(`poste|${company}|${title}`);
    const known = keys.find((key) => seen.has(key));
    if (known) {
      const original = seen.get(known);
      duplicates.push({ ...offer, duplicateOf: original });
      // Le doublon apporte parfois une URL : elle désigne aussi cette offre.
      for (const key of keys) seen.set(key, original);
    }
    else {
      for (const key of keys) seen.set(key, offer.id);
      kept.push(offer);
    }
  }
  return { offers: kept, duplicates };
};

export const rank = (offers, profile, options = {}) => {
  const prefs = profile.preferences ?? {};
  const excluded = new Set(
    [
      ...(options.excludedCompanies ?? []),
      ...(prefs.excludedCompanies ?? []),
    ].map(norm),
  );
  const kept = [];
  const dropped = [];
  for (const offer of offers) {
    if (excluded.has(norm(offer.company))) dropped.push(offer);
    else kept.push(scoreOffer(offer, profile, prefs));
  }
  kept.sort((a, b) => b.score - a.score || a.id.localeCompare(b.id));
  return { offers: kept, excluded: dropped };
};

export const createRegistry = () => ({ version: 1, users: {} });

const userState = (registry, user) =>
  registry.users[user] ?? { offers: {}, companies: {} };

const withUser = (registry, user, patch) => {
  if (!user) throw new Error("user required");
  const current = userState(registry, user);
  const users = { ...registry.users, [user]: { ...current, ...patch } };
  return { ...registry, users };
};

// Idempotent : répéter la même décision ne change rien au registre.
export const apply = (registry, input) => {
  const { user, offerId, decision, company } = input;
  const at = input.at ?? new Date().toISOString();
  if (!user) throw new Error("user required");
  const current = userState(registry, user);
  if (company !== undefined) {
    if (!COMPANY_DECISIONS.includes(decision) && input.excluded === undefined) {
      throw new Error(`unknown decision: ${decision}`);
    }
    const companies = { ...current.companies };
    for (const name of Object.keys(companies)) {
      if (norm(name) === norm(company)) delete companies[name];
    }
    if (decision !== "revoke_exclusion" && input.excluded !== false)
      companies[company] = { excluded: true, at };
    return withUser(registry, user, { companies });
  }
  if (!OFFER_DECISIONS.includes(decision)) {
    throw new Error(`unknown decision: ${decision}`);
  }
  if (current.offers[offerId]?.decision === decision) return registry;
  const offers = { ...current.offers, [offerId]: { decision, at } };
  return withUser(registry, user, { offers });
};

export const excludedCompanies = (registry, user) =>
  Object.entries(userState(registry, user).companies)
    .filter(([, entry]) => entry.excluded)
    .map(([company]) => company);

export const decisions = (registry, user) => userState(registry, user).offers;

// Seules les offres explicitement retenues peuvent ensuite être générées.
export const retainedOffers = (offers, registry, user) => {
  const kept = decisions(registry, user);
  const excluded = new Set(excludedCompanies(registry, user).map(norm));
  return offers.filter((offer) => {
    const retained = kept[offer.id]?.decision === "retain";
    return retained && !excluded.has(norm(offer.company));
  });
};

export const registryPath = () => path.join(HERE, "private", "decisions.json");

export const readRegistry = (file) => {
  if (!fs.existsSync(file)) return createRegistry();
  const parsed = JSON.parse(fs.readFileSync(file, "utf8"));
  if (parsed?.version !== 1) throw new Error("unsupported registry version");
  return parsed;
};

export const writeRegistry = (file, registry) => {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  fs.writeFileSync(`${file}.tmp`, `${JSON.stringify(registry, null, 2)}\n`, {
    mode: 0o600,
  });
  fs.renameSync(`${file}.tmp`, file);
};

// Usage : node triage.mjs triage --user=<id>
//         node triage.mjs apply '{"offerId":"J01","decision":"retain"}' --user=<id>
const run = (argv) => {
  const flags = Object.fromEntries(
    argv.filter((a) => a.startsWith("--")).map((a) => a.slice(2).split("=")),
  );
  const [verb, ...args] = argv.filter((a) => !a.startsWith("--"));
  const user = flags.user ?? "";
  const file = flags.registry ?? registryPath();
  const registry = readRegistry(file);

  if (verb === "triage") {
    const source = flags.fixtures ?? path.join(HERE, "fixtures.json");
    const fixtures = JSON.parse(fs.readFileSync(source, "utf8"));
    const all = [
      ...fixtures.offers,
      ...(fixtures.duplicate ? [fixtures.duplicate] : []),
    ];
    const { offers, duplicates } = dedupe(all);
    const result = rank(offers, fixtures.profile, {
      excludedCompanies: excludedCompanies(registry, user),
    });
    const report = { criteria: CRITERIA, ...result, duplicates };
    report.decisions = decisions(registry, user);
    console.log(JSON.stringify(report, null, 2));
    return;
  }
  if (verb === "apply") {
    const next = apply(registry, { user, ...JSON.parse(args[0] ?? "{}") });
    writeRegistry(file, next);
    console.log(JSON.stringify({ verb, user, registry: file }));
    return;
  }
  console.log("Usage: triage.mjs triage|apply '<json>' --user=<id>");
};

if (process.argv[1]?.endsWith("triage.mjs")) run(process.argv.slice(2));
