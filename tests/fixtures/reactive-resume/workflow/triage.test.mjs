// PRD-179 — tests du tri des offres et du registre des décisions.
// Fixtures fictives, aucun réseau, aucune donnée réelle.
// Profil et préférences inventés : ils ne décrivent aucune personne réelle.

import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import * as triage from "./triage.mjs";

const profile = {
  skills: ["Illustrator", "InDesign", "typographie"],
  experience: [
    { id: "F01", fact: "Création de motifs pour un projet textile" },
    { id: "F02", fact: "Mise en page d'un catalogue" },
  ],
  preferences: {
    preferredContracts: ["CDI"],
    preferredLocations: ["Ville fictive A"],
    workMode: "hybride apprécié",
  },
};

// id | entreprise | poste | contrat | lieu | organisation | exigences
const rows = `
J01|A|Graphiste textile|CDI|Ville fictive A|Hybride|motifs,Illustrator
J02|B|Brand Designer|CDI|Ville fictive A|Hybride|typographie
J03|C|Directeur artistique senior|CDI|Ville fictive A|Sur site|management
J04|D|Graphiste édition|CDD|Ville fictive B|Hybride|mise en page,InDesign
J05|A|Designer packaging|CDI|Ville fictive A|Hybride|packaging
J06|E|Motion Designer|Freelance|Zone fictive|Télétravail|animation 3D
`;

const lines = rows.trim().split("\n");
const offers = lines.map((row) => {
  const [id, company, title, contract, location, workMode, requirements] =
    row.split("|");
  const offer = { id, company, title, contract, location, workMode };
  offer.requirements = requirements.split(",");
  offer.source = `https://example.com/jobs/${id}`;
  return offer;
});

const at = (offerId, decision) => ({ offerId, decision });
const source = [...offers, { ...offers[0], id: "J11" }];
const ranked = (registry = triage.createRegistry(), user = "user-a") =>
  triage.rank(triage.dedupe(source).offers, profile, {
    excludedCompanies: triage.excludedCompanies(registry, user),
  });

test("déduplique, classe et justifie chaque offre", () => {
  const { offers: kept, duplicates } = triage.dedupe(source);
  assert.equal(kept.length, 6);
  assert.deepEqual(
    duplicates.map((d) => [d.id, d.duplicateOf]),
    [["J11", "J01"]],
  );
  const result = ranked();
  assert.deepEqual(
    result.offers.map((o) => o.id),
    ["J01", "J02", "J04", "J05", "J03", "J06"],
  );
  for (const offer of result.offers) {
    assert.ok(offer.reasons.length > 0, offer.id);
    assert.ok(offer.uncertainties.length > 0, offer.id);
  }
  assert.ok(result.offers[0].reasons.some((r) => r.includes("Illustrator")));
  assert.ok(result.offers[0].uncertainties.some((u) => u.includes("date")));
  const last = result.offers.at(-1);
  assert.equal(last.reasons[0], "aucun critère du profil ne correspond");
});

test("un refus ponctuel n'exclut pas l'entreprise, l'exclusion si", () => {
  const ignored = triage.apply(triage.createRegistry(), {
    user: "user-a",
    ...at("J03", "ignore"),
  });
  assert.deepEqual(triage.excludedCompanies(ignored, "user-a"), []);
  assert.ok(ranked(ignored).offers.some((o) => o.id === "J03"));

  const excluded = triage.apply(ignored, {
    user: "user-a",
    company: "A",
    decision: "exclude_company",
  });
  const result = ranked(excluded);
  assert.ok(!result.offers.some((o) => o.id === "J01"));
  assert.deepEqual(
    result.excluded.map((o) => o.id),
    ["J01", "J05"],
  );

  const revoked = triage.apply(excluded, {
    user: "user-a",
    company: "A",
    decision: "revoke_exclusion",
  });
  assert.deepEqual(triage.excludedCompanies(revoked, "user-a"), []);
  assert.ok(ranked(revoked).offers.some((o) => o.id === "J01"));
});

test("déduplique le même poste publié sous deux URL", () => {
  const other = { ...offers[0], id: "J12", source: "https://example.org/x" };
  other.company = " a ";
  const { duplicates } = triage.dedupe([offers[0], other]);
  assert.deepEqual(
    duplicates.map((d) => [d.id, d.duplicateOf]),
    [["J12", "J01"]],
  );
  const unnamed = [{ id: "J13" }, { id: "J14" }];
  assert.equal(triage.dedupe(unnamed).duplicates.length, 0);
});

test("l'URL d'un doublon désigne aussi l'offre gardée", () => {
  const first = { ...offers[0], source: "" };
  const second = { ...offers[0], id: "J17", source: "https://example.org/y" };
  const third = { id: "J18", source: second.source };
  const { duplicates } = triage.dedupe([first, second, third]);
  assert.deepEqual(
    duplicates.map((d) => [d.id, d.duplicateOf]),
    [
      ["J17", "J01"],
      ["J18", "J01"],
    ],
  );
});

test("une exigence vide ou répétée n'augmente pas le score", () => {
  const score = (requirements) =>
    triage.rank([{ id: "J15", requirements }], profile).offers[0].score;
  assert.equal(score(["", "  "]), 0);
  assert.equal(score(["motifs", "Motifs ", "motifs"]), score(["motifs"]));
});

test("l'exclusion d'entreprise ignore la casse et les espaces", () => {
  const offer = { id: "J16", company: "Studio Fictif" };
  const decide = (registry, decision, company) =>
    triage.apply(registry, { user: "user-a", company, decision });
  let registry = triage.apply(triage.createRegistry(), {
    user: "user-a",
    ...at("J16", "retain"),
  });
  registry = decide(registry, "exclude_company", " studio  fictif ");
  const names = triage.excludedCompanies(registry, "user-a");
  const result = triage.rank([offer], profile, { excludedCompanies: names });
  assert.equal(result.offers.length, 0);
  assert.deepEqual(
    triage.retainedOffers([offer], registry, "user-a"),
    [],
  );
  registry = decide(registry, "revoke_exclusion", "STUDIO FICTIF");
  assert.deepEqual(triage.excludedCompanies(registry, "user-a"), []);
});

test("mémorise hors session, idempotent et corrigeable", () => {
  const file = path.join(
    fs.mkdtempSync(path.join(os.tmpdir(), "career-")),
    "decisions.json",
  );
  const first = triage.apply(triage.createRegistry(), {
    user: "user-a",
    ...at("J01", "retain"),
    at: "2026-01-01T00:00:00.000Z",
  });
  const again = triage.apply(first, {
    user: "user-a",
    ...at("J01", "retain"),
    at: "2026-02-02T00:00:00.000Z",
  });
  assert.deepEqual(again, first);
  const corrected = triage.apply(first, {
    user: "user-a",
    ...at("J01", "ignore"),
  });
  assert.equal(corrected.users["user-a"].offers.J01.decision, "ignore");
  assert.throws(() =>
    triage.apply(first, { user: "user-a", ...at("J01", "peut-être") }),
  );

  triage.writeRegistry(file, first);
  const reloaded = triage.readRegistry(file);
  assert.equal(reloaded.users["user-a"].offers.J01.decision, "retain");
});

test("sépare les utilisateurs et ne garde que les offres retenues", () => {
  const registry = triage.apply(triage.createRegistry(), {
    user: "user-a",
    ...at("J01", "retain"),
  });
  const other = triage.apply(registry, {
    user: "user-b",
    ...at("J02", "retain"),
  });
  assert.equal(other.users["user-a"].offers.J01.decision, "retain");
  assert.equal(other.users["user-b"].offers.J01, undefined);
  const deferred = triage.apply(other, {
    user: "user-a",
    ...at("J04", "defer"),
  });
  const kept = ranked(deferred).offers;
  assert.deepEqual(
    triage.retainedOffers(kept, deferred, "user-a").map((o) => o.id),
    ["J01"],
  );
  assert.deepEqual(
    triage.retainedOffers(kept, deferred, "user-b").map((o) => o.id),
    ["J02"],
  );
});

test("le parcours en ligne de commande survit à une nouvelle session", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "career-"));
  const file = path.join(dir, "decisions.json");
  const fixtures = path.join(dir, "fixtures.json");
  const script = fileURLToPath(new URL("./triage.mjs", import.meta.url));
  fs.writeFileSync(fixtures, JSON.stringify({ profile, offers }));
  const flags = ["--user=user-a", `--registry=${file}`];
  const cli = (args) =>
    execFileSync(process.execPath, [script, ...args, ...flags], {
      encoding: "utf8",
    });
  cli(["apply", JSON.stringify(at("J01", "retain"))]);
  const report = JSON.parse(cli(["triage", `--fixtures=${fixtures}`]));
  assert.equal(report.decisions.J01.decision, "retain");
  assert.equal(report.offers.length, 6);
  assert.equal(report.offers[0].id, "J01");
});
