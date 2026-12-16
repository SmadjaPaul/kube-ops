// tests/fixtures/reactive-resume/tracking/tracker.test.mjs
// PRD-181 — fictional fixtures and a test recipient only: no network, no mail
// account, no real application. This suite plays the PRD-181 recipe.

import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import * as tracker from "./tracker.mjs";

const OFFER = { id: "J01", company: "Studio fictif A", title: "Graphiste" };
OFFER.source = `https://example.com/jobs/${OFFER.id}`;
const CV = { digest: `sha256:${"a".repeat(64)}`, path: "private/cv/cv-v1.cv" };
const CV2 = { digest: "sha256:bb" };
const NOW = "2026-12-08T09:00:00.000Z";
const TO = "test@example.com";

function seed(state, over = {}) {
  return tracker.recordApplication(state, {
    offer: OFFER,
    decision: "retained",
    channel: "email",
    destination: TO,
    cv: CV,
    now: NOW,
    ...over,
  });
}

function sent(state, over = {}) {
  const { app } = seed(state, over);
  tracker.approveApplication(state, app.id, { now: NOW });
  tracker.markSent(state, app.id, { now: over.at ?? NOW });
  return app;
}

test("associe offre, décision, CV, canal, date et statut", () => {
  const { app, created } = seed(tracker.createState());
  assert.equal(created, true);
  assert.deepEqual(app.offer, OFFER);
  assert.equal(app.decision, "retained");
  assert.deepEqual(app.cv, CV);
  assert.equal(app.channel, "email");
  assert.equal(app.destination, TO);
  assert.equal(app.status, "draft");
  assert.equal(app.createdAt, NOW);
});

test("déduplique une offre déjà suivie par sa source", () => {
  const state = tracker.createState();
  seed(state);
  const { app, created } = seed(state, { offer: { ...OFFER, id: "J11" } });
  assert.equal(created, false);
  assert.equal(app.id, "APP-J01-email-1");
  assert.equal(state.applications.length, 1);
});

test("exige une approbation et l'invalide si le document ou le destinataire change", () => {
  const state = tracker.createState();
  const { app } = seed(state);
  const send = () => tracker.markSent(state, app.id, { now: NOW });
  assert.throws(send, /approbation/i);
  tracker.approveApplication(state, app.id, { now: NOW });
  assert.equal(app.status, "approved");
  tracker.updateApplication(state, app.id, { cv: CV2 }, NOW);
  assert.equal(app.approval, null);
  assert.equal(app.status, "draft");
  assert.throws(send, /approbation/i);
  tracker.approveApplication(state, app.id, { now: NOW });
  tracker.updateApplication(
    state,
    app.id,
    { destination: "x@test.example" },
    NOW,
  );
  assert.equal(app.approval, null);
  assert.throws(send, /approbation/i);
});

test("rejoue un envoi sans doublon et garde la version du document", () => {
  const state = tracker.createState();
  const { app } = seed(state);
  tracker.approveApplication(state, app.id, { now: NOW });
  const send = (key) =>
    tracker.markSent(state, app.id, { now: NOW, idempotencyKey: key });
  const first = send("k1");
  const replay = send("k1");
  assert.equal(first.changed, true);
  assert.equal(replay.changed, false);
  assert.equal(replay.duplicate, true);
  assert.equal(app.sentCv, CV.digest);
  assert.equal(app.status, "sent");
  assert.throws(() => send("k2"), /déjà envoyée/i);
});

test("qualifie les canaux : brouillon email, portail, destinataire refusé", () => {
  const state = tracker.createState();
  const { app } = seed(state);
  const draft = tracker.prepareDraft(app, { now: NOW });
  assert.equal(draft.kind, "email");
  assert.equal(draft.to, TO);
  assert.match(draft.subject, /Graphiste/);
  assert.equal(app.sentAt, undefined);
  assert.throws(() => seed(state, { destination: "nope" }), /email invalide/i);
  const portal = { channel: "portal", destination: TO };
  assert.throws(() => seed(state, portal), /portail/i);
  const onPortal = seed(state, {
    offer: { ...OFFER, id: "J03" },
    channel: "portal",
    destination: "https://example.com/jobs/J03/apply",
  });
  tracker.approveApplication(state, onPortal.app.id, { now: NOW });
  tracker.markSent(state, onPortal.app.id, { now: NOW });
  assert.equal(onPortal.app.status, "sent");
});

test("annule une action en attente, suit la réponse et compte les statuts", () => {
  const state = tracker.createState();
  const { app } = seed(state);
  tracker.approveApplication(state, app.id, { now: NOW });
  tracker.cancel(state, app.id, { now: NOW });
  assert.equal(app.status, "cancelled");
  assert.equal(app.approval, null);
  const old = { offer: { ...OFFER, id: "J02" }, at: "2026-11-01" };
  const other = sent(state, old);
  const due = tracker.dueReminders(state, { now: NOW, delayDays: 7 });
  assert.deepEqual(
    due.map((item) => item.id),
    [other.id],
  );
  tracker.prepareDraft(other, { relance: true, now: NOW });
  assert.equal(tracker.dueReminders(state, { now: NOW }).length, 0);
  tracker.cancel(state, other.id, { now: NOW });
  assert.equal(other.pending, null);
  assert.equal(other.status, "sent");
  const cancelSent = () => tracker.cancel(state, other.id, { now: NOW });
  assert.throws(cancelSent, /déjà envoyée/i);
  tracker.recordReply(state, other.id, { now: NOW, outcome: "responded" });
  assert.equal(other.status, "responded");
  assert.throws(
    () => tracker.prepareDraft(other, { relance: true, now: NOW }),
    /relance/,
  );
  const summary = tracker.summarize(state, { now: NOW, delayDays: 7 });
  assert.equal(summary.total, 2);
  assert.equal(summary.byStatus.cancelled, 1);
  assert.equal(summary.byStatus.responded, 1);
});

test("reprend après une session sans dupliquer la candidature", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "career-tracking-"));
  const cvPath = path.join(dir, "cv.txt");
  fs.writeFileSync(cvPath, "CV fictif\n");
  const snapshot = tracker.snapshotCv(cvPath, path.join(dir, "cv"));
  const statePath = path.join(dir, "applications.json");
  const state = tracker.createState();
  const { app } = seed(state, { cv: snapshot });
  tracker.approveApplication(state, app.id, { now: NOW });
  tracker.saveState(statePath, state);
  const reloaded = tracker.loadState(statePath);
  const again = seed(reloaded, {
    offer: { ...OFFER, id: "J11" },
    cv: snapshot,
  });
  assert.equal(again.created, false);
  assert.equal(reloaded.applications.length, 1);
  assert.equal(app.cv.digest, snapshot.digest);
  assert.ok(fs.existsSync(snapshot.path));
});

test("keeps the state and the CV snapshot private (0600, 0700)", () => {
  process.umask(0o022);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "career-tracking-"));
  const mode = (file) => fs.statSync(file).mode & 0o777;
  const cvPath = path.join(dir, "cv.txt");
  fs.writeFileSync(cvPath, "CV fictif\n");
  const snapshot = tracker.snapshotCv(cvPath, path.join(dir, "private", "cv"));
  const statePath = path.join(dir, "private", "state", "applications.json");
  tracker.saveState(statePath, tracker.createState());
  for (const file of [snapshot.path, statePath]) {
    assert.equal(mode(file), 0o600, file);
    assert.equal(mode(path.dirname(file)), 0o700, file);
  }
  fs.chmodSync(statePath, 0o644);
  tracker.saveState(statePath, tracker.createState());
  assert.equal(mode(statePath), 0o600);
});
