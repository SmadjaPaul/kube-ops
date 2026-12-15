// tests/fixtures/reactive-resume/tracking/tracker.mjs
// PRD-181 — local tracker: prepare, approve, record, follow up. No network.

import fs from "node:fs";
import path from "node:path";
import { createHash } from "node:crypto";

export const CHANNELS = ["email", "portal", "manual"];
export class TrackerError extends Error {}
export const createState = () => ({ version: 1, applications: [] });

function find(state, id) {
  const app = state.applications.find((item) => item.id === id);
  if (!app) throw new TrackerError(`application inconnue: ${id}`);
  return app;
}

function checkDestination(channel, destination) {
  if (!destination?.trim()) throw new TrackerError("destinataire requis");
  const email = /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(destination);
  const url = /^https?:\/\//.test(destination);
  if (channel === "email" && !email) throw new TrackerError("email invalide");
  if (channel === "portal" && !url) throw new TrackerError("portail attendu");
}

// Keeps the exact bytes that were reviewed.
export function snapshotCv(sourcePath, targetDir) {
  const bytes = fs.readFileSync(sourcePath);
  const hash = createHash("sha256").update(bytes).digest("hex");
  fs.mkdirSync(targetDir, { recursive: true, mode: 0o700 });
  const target = path.join(targetDir, `${hash}.cv`);
  fs.copyFileSync(sourcePath, target);
  // The copy takes the mode of the source: restrict it to the owner.
  fs.chmodSync(target, 0o600);
  return { digest: `sha256:${hash}`, path: target };
}

export function recordApplication(state, input) {
  const { offer, decision, channel, destination, cv, now } = input;
  const incomplete = !offer?.id || !offer?.company || !offer?.source;
  if (incomplete) throw new TrackerError("offre incomplète");
  if (!CHANNELS.includes(channel)) throw new TrackerError(`canal: ${channel}`);
  checkDestination(channel, destination);
  if (!cv?.digest) throw new TrackerError("version du CV requise");
  // Same offer: a replayed step must not duplicate the candidature.
  const seen = state.applications.find(
    (item) => item.offer.source === offer.source && item.status !== "cancelled",
  );
  if (seen) return { app: seen, created: false };
  const app = {
    id: `APP-${offer.id}-${channel}-${state.applications.length + 1}`,
    offer,
    decision: decision ?? "undecided",
    channel,
    destination,
    cv: { digest: cv.digest, path: cv.path ?? null },
    status: "draft",
    createdAt: now,
    updatedAt: now,
  };
  state.applications.push(app);
  return { app, created: true };
}

export function updateApplication(state, id, patch, now) {
  const app = find(state, id);
  if (app.sentAt) throw new TrackerError("déjà envoyée: correction refusée");
  const before = `${app.cv.digest}|${app.destination}`;
  if (patch.destination) {
    checkDestination(app.channel, patch.destination);
    app.destination = patch.destination;
  }
  if (patch.cv?.digest)
    app.cv = { digest: patch.cv.digest, path: patch.cv.path ?? null };
  // A changed document or destination no longer covers the approval.
  if (`${app.cv.digest}|${app.destination}` !== before) {
    app.approval = null;
    if (app.status === "approved") app.status = "draft";
  }
  app.updatedAt = now;
  return app;
}

export function approveApplication(state, id, options = {}) {
  const app = find(state, id);
  if (app.sentAt) throw new TrackerError("déjà envoyée");
  if (app.status === "cancelled") throw new TrackerError("candidature annulée");
  app.approval = {
    cv: app.cv.digest,
    to: app.destination,
    channel: app.channel,
  };
  app.approvedAt = options.now;
  app.status = "approved";
  app.updatedAt = options.now;
  return app;
}

export function markSent(state, id, options = {}) {
  const app = find(state, id);
  const key = options.idempotencyKey ?? `sent:${app.id}`;
  if (app.sentAt) {
    if (app.sentKey === key) return { app, changed: false, duplicate: true };
    throw new TrackerError("déjà envoyée");
  }
  const a = app.approval;
  if (!a) throw new TrackerError("approbation requise avant envoi");
  const ok = a.cv === app.cv.digest && a.to === app.destination;
  if (!ok) throw new TrackerError("approbation invalide: document modifié");
  if (app.status !== "approved")
    throw new TrackerError(`statut: ${app.status}`);
  app.sentAt = options.now;
  app.sentCv = app.cv.digest;
  app.sentKey = key;
  app.status = "sent";
  app.updatedAt = options.now;
  return { app, changed: true, duplicate: false };
}

export function recordReply(state, id, options = {}) {
  const app = find(state, id);
  if (!app.sentAt) throw new TrackerError("aucune candidature envoyée");
  const outcome = options.outcome ?? "responded";
  const known = ["responded", "declined"].includes(outcome);
  if (!known) throw new TrackerError(`issue: ${outcome}`);
  app.status = outcome;
  app.pending = null;
  app.updatedAt = options.now;
  return app;
}

// Cancels the pending action (a planned relance) or the candidature itself.
export function cancel(state, id, options = {}) {
  const app = find(state, id);
  if (app.pending) app.pending = null;
  else if (app.sentAt) throw new TrackerError("déjà envoyée: rien à annuler");
  else Object.assign(app, { status: "cancelled", approval: null });
  app.updatedAt = options.now;
  return app;
}

// Prepares a draft; a relance is scheduled as a pending action.
export function prepareDraft(app, options = {}) {
  const relance = options.relance === true;
  if (relance && app.status !== "sent") throw new TrackerError("relance");
  if (!relance && app.channel !== "email") throw new TrackerError("canal");
  if (relance) app.pending = { kind: "relance", at: options.now };
  const intro = relance ? "Je relance" : "Je vous adresse";
  return {
    kind: relance && app.channel !== "email" ? "note" : "email",
    to: app.destination,
    subject: `${relance ? "Relance" : "Candidature"} — ${app.offer.title} (${app.offer.company})`,
    body: `Bonjour,\n\n${intro} ma candidature au poste de ${app.offer.title} chez ${app.offer.company}.\nCV ${app.cv.digest.slice(0, 13)}.\n\nCordialement,`,
  };
}

export function dueReminders(state, options = {}) {
  const days = options.delayDays ?? 7;
  const limit = new Date(options.now).getTime() - days * 86_400_000;
  const isDue = (item) =>
    item.status === "sent" &&
    !item.pending &&
    new Date(item.sentAt).getTime() <= limit;
  return state.applications.filter(isDue);
}

export function summarize(state, options = {}) {
  const byStatus = {};
  for (const app of state.applications) {
    byStatus[app.status] = (byStatus[app.status] ?? 0) + 1;
  }
  const total = state.applications.length;
  return { total, byStatus, dueReminders: dueReminders(state, options).length };
}

export const loadState = (file) =>
  fs.existsSync(file)
    ? JSON.parse(fs.readFileSync(file, "utf8"))
    : createState();

export function saveState(file, state) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  fs.writeFileSync(file, `${JSON.stringify(state, null, 2)}\n`, {
    mode: 0o600,
  });
  // The write keeps the mode of an existing file: restrict it too.
  fs.chmodSync(file, 0o600);
}
