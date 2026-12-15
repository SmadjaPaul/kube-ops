// PRD-180 : le parcours « offre retenue → CV personnalisé » ne perd jamais la
// main de l'utilisatrice : rien n'est inventé, rien n'est écrasé.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import {
  buildTailoredCv,
  exportDraft,
  hash,
  renderAtsText,
  saveDraft,
} from "./generate-cv.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const CLI = path.join(HERE, "generate-cv.mjs");
const SAMPLE = path.join(HERE, "sample.json");
const INPUT = JSON.parse(fs.readFileSync(SAMPLE, "utf8"));
const store = () => fs.mkdtempSync(path.join(os.tmpdir(), "career-cv-"));
const HEADINGS = ["EXPERIENCE", "PROJETS", "COMPETENCES", "FORMATION"];
const strings = (value) =>
  typeof value === "string"
    ? [value]
    : Object.values(value ?? {}).flatMap(strings);
const cli = (args) =>
  execFileSync(process.execPath, [CLI, ...args], { encoding: "utf8" });
const draftFile = (directory, offer) =>
  path.join(directory, "drafts", offer, "draft.json");

test("sélectionne les faits et projets en correspondance avec l'offre", () => {
  const cv = buildTailoredCv(INPUT, "J01");
  assert.deepEqual(cv.facts, [INPUT.profile.experience[0].fact]);
  assert.deepEqual(cv.projects, [
    INPUT.profile.projects[0].title,
    INPUT.profile.projects[0].summary,
  ]);
});

test("signale les compétences manquantes sans les inventer", () => {
  const cv = buildTailoredCv(INPUT, "J05");
  const text = renderAtsText(cv).toLowerCase();
  assert.deepEqual(cv.gaps.map((gap) => gap.requirement).sort(), [
    "After Effects",
    "animation 3D",
  ]);
  assert.ok(!text.includes("animation"));
  assert.ok(!text.includes("after effects"));
  assert.deepEqual(cv.skills, INPUT.profile.skills);
});

test("une correspondance partielle reste un écart non revendiqué", () => {
  const cv = buildTailoredCv(INPUT, "J01");
  const gap = cv.gaps.find(
    (entry) => entry.requirement === "production textile",
  );
  assert.equal(gap.level, "partielle");
  assert.ok(!renderAtsText(cv).toLowerCase().includes("production textile"));
});

test("le CV ne contient que des éléments du profil", () => {
  const allowed = new Set([...HEADINGS, ...strings(INPUT.profile)]);
  for (const line of renderAtsText(buildTailoredCv(INPUT, "J01"))
    .split("\n")
    .map((entry) => entry.trim())
    .filter(Boolean)) {
    assert.ok(allowed.has(line), `ligne non issue du profil : ${line}`);
  }
});

test("une modification manuelle n'est jamais écrasée", () => {
  const directory = store();
  const first = saveDraft(directory, buildTailoredCv(INPUT, "J01"));
  assert.equal(first.status, "written");
  const again = saveDraft(directory, buildTailoredCv(INPUT, "J01"));
  assert.equal(again.status, "written");
  assert.equal(again.revision, first.revision + 1);
  const draft = JSON.parse(fs.readFileSync(first.draft, "utf8"));
  draft.facts[0] = "Texte corrigé à la main";
  fs.writeFileSync(first.draft, JSON.stringify(draft, null, 2));
  const second = saveDraft(directory, buildTailoredCv(INPUT, "J01"));
  assert.equal(second.status, "conflict");
  const kept = JSON.parse(fs.readFileSync(first.draft, "utf8"));
  assert.equal(kept.facts[0], "Texte corrigé à la main");
  assert.ok(fs.existsSync(second.candidate));
});

test("le générateur n'ouvre aucune connexion", () => {
  const source = fs.readFileSync(CLI, "utf8");
  assert.ok(!/\bfetch\(|node:https?|node:net|XMLHttpRequest/.test(source));
});

test("l'export porte le texte approuvé, son rapport et son empreinte", () => {
  const directory = store();
  const args = [
    "generate",
    "--input",
    SAMPLE,
    "--offer",
    "J01",
    "--store",
    directory,
  ];
  const generated = JSON.parse(cli(args));
  assert.equal(generated.status, "written");
  assert.ok(generated.editLink.startsWith("file://"));
  const draft = JSON.parse(
    fs.readFileSync(draftFile(directory, "J01"), "utf8"),
  );
  const summary = JSON.parse(
    cli(["export", "--offer", "J01", "--store", directory]),
  );
  assert.equal(summary.status, "exported");
  const text = fs.readFileSync(summary.exportPath, "utf8");
  assert.equal(text, renderAtsText(draft));
  const report = JSON.parse(
    fs.readFileSync(path.join(directory, "exports", "J01.report.json"), "utf8"),
  );
  assert.equal(report.sha256, summary.sha256);
  assert.equal(summary.sha256, hash(text));
  assert.equal(report.checks.ok, true);
  fs.writeFileSync(summary.exportPath, "document altéré\n");
  assert.notEqual(
    hash(text),
    hash(fs.readFileSync(summary.exportPath, "utf8")),
  );
});

test("un lien non sécurisé, dupliqué ou mal ordonné bloque l'export", async () => {
  const { validateExport } = await import("./generate-cv.mjs");
  const directory = store();
  const cv = buildTailoredCv(INPUT, "J01");
  cv.links = [
    "http://example.com/p",
    "https://example.com/p",
    "https://example.com/p",
  ];
  const checks = validateExport(cv, renderAtsText(cv));
  assert.equal(checks.ok, false);
  assert.ok(checks.problems.some((entry) => entry.includes("non sécurisé")));
  assert.ok(checks.problems.some((entry) => entry.includes("dupliqué")));
  assert.equal(exportDraft(directory, cv).status, "rejected");
  assert.ok(!fs.existsSync(path.join(directory, "exports")));
  const order = validateExport(cv, "NOM\n\nPROJETS\n\nEXPERIENCE\n");
  assert.ok(order.problems.some((entry) => entry.includes("ordre de lecture")));
});

test("CV, proposition et export restent privés (0600, 0700)", () => {
  process.umask(0o022);
  const directory = store();
  const mode = (file) => fs.statSync(file).mode & 0o777;
  const cv = buildTailoredCv(INPUT, "J01");
  const first = saveDraft(directory, cv);
  const draft = JSON.parse(fs.readFileSync(first.draft, "utf8"));
  draft.facts[0] = "Texte corrigé à la main";
  fs.writeFileSync(first.draft, JSON.stringify(draft));
  const { candidate } = saveDraft(directory, cv);
  const exported = exportDraft(directory, cv);
  const report = path.join(directory, "exports", "J01.report.json");
  for (const file of [first.draft, candidate, exported.exportPath, report]) {
    assert.equal(mode(file), 0o600, file);
    assert.equal(mode(path.dirname(file)), 0o700, file);
  }
  // Un export déjà présent avec des droits larges est resserré.
  fs.chmodSync(exported.exportPath, 0o644);
  exportDraft(directory, cv);
  assert.equal(mode(exported.exportPath), 0o600);
  assert.equal(mode(path.join(directory, "drafts")), 0o700);
});

test("un identifiant d'offre hors format n'écrit rien", () => {
  const root = store();
  const cv = buildTailoredCv(INPUT, "J01");
  cv.offer.id = "../../evasion";
  assert.throws(() => saveDraft(path.join(root, "private"), cv), /refusé/);
  assert.throws(() => exportDraft(path.join(root, "private"), cv), /refusé/);
  assert.deepEqual(fs.readdirSync(root), []);
});
