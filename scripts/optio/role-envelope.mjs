#!/usr/bin/env node
// PLT-676 : enveloppe de rôle Optio (contrat factory.optio-roles/v1, agent-harness
// docs/optio-pi-roles.md). Côté kube-ops : signature par le dispatcher et vérification par le
// publicateur de verdict. Même logique et mêmes raisons de refus que
// factory/harnesses/pi/role-envelope.mjs ; tests/fixtures/optio-roles-v1.json (copie à
// l'identique du contrat d'agent-harness) le prouve des deux côtés.
//
// Usage :
//   node role-envelope.mjs verify --task-file F --task-id ID --keys F --repo owner/nom --now SECONDES
//     -> {"ok":true,"envelope":{...,"sha256"}} code 0, ou {"ok":false,"reason":"..."} code 1
//   node role-envelope.mjs sign --payload F --prompt-rest F --key PEM
//     -> la ligne FACTORY_ROLE_ENVELOPE=... ; prompt_sha256 est calculé ici, jamais fourni
// Code 2 : usage.
import crypto from "node:crypto";
import fs from "node:fs";
import { fileURLToPath } from "node:url";

export const ENVELOPE_PREFIX = "FACTORY_ROLE_ENVELOPE=";
const DOMAIN = "factory-role-envelope/v1.";
const MAX_LIFETIME = 7 * 24 * 3600;
const CLOCK_SKEW = 300;
const SHA = /^[a-f0-9]{40}$/;
const SOURCE_TAIL = /^(?:\n\*Source: \[[^\]\n]*\]\([^)\n]*\)\*)?\n?$/;

export const ROLES = Object.freeze({
  "repo-worker": { needs: [] },
  repair: { needs: ["pr", "head", "head_ref", "base"] },
  "pr-reviewer": { needs: ["pr", "head", "base"] },
  "post-merge-verifier": { needs: ["pr", "head"] },
  investigator: { needs: [] },
});

const FIELDS = new Set(["v", "kid", "role", "repo", "ticket", "pr", "head", "head_ref", "base", "model", "iat", "exp", "nonce", "prompt_sha256"]);

function fail(reason) {
  throw new Error(reason);
}

const b64url = (value) => Buffer.from(value).toString("base64url");
export const sha256 = (value) => crypto.createHash("sha256").update(value).digest("hex");

export function validHeadRef(value) {
  return typeof value === "string" && /^[A-Za-z0-9._/-]{1,200}$/.test(value) && !value.startsWith("-") &&
    !value.startsWith("refs/") && !value.startsWith("/") && !value.endsWith("/") && !value.endsWith(".lock") &&
    !value.includes("..") && !value.includes("//") && !value.split("/").some((part) => part.startsWith(".")) &&
    !["main", "master", "HEAD"].includes(value);
}

export function signEnvelope(payload, privateKey) {
  const body = b64url(JSON.stringify(payload));
  const signature = crypto.sign(null, Buffer.from(DOMAIN + body), privateKey);
  return `${ENVELOPE_PREFIX}v1.${body}.${b64url(signature)}`;
}

// Optio 0.26.4 renderTaskFile : `# <titre>`, ligne vide, prompt, ligne vide, `---`,
// `*Optio Task ID: <id>*`, ligne de source facultative.
export function parseTaskFile(taskFile, taskId) {
  const id = String(taskId).replace(/[^A-Za-z0-9-]/g, "");
  // Même règle que la regex d'agent-harness, sans regex construite à partir de l'identifiant :
  // la dernière occurrence du marqueur, suivie au plus d'une ligne de source et d'un saut de ligne.
  const marker = "\n\n---\n*Optio Task ID: " + id + "*";
  const at = taskFile.lastIndexOf(marker);
  const end = at >= 0 && SOURCE_TAIL.test(taskFile.slice(at + marker.length)) ? at : -1;
  const start = taskFile.indexOf("\n\n");
  if (!id || !taskFile.startsWith("# ") || start < 0 || end < start) fail("invalid_task_file");
  const prompt = taskFile.slice(start + 2, end);
  const newline = prompt.indexOf("\n");
  const line = newline < 0 ? prompt : prompt.slice(0, newline);
  if (!line.startsWith(ENVELOPE_PREFIX)) fail("role_envelope_missing");
  return { line, promptSha256: sha256(newline < 0 ? "" : prompt.slice(newline + 1)) };
}

export function checkKeys(keys) {
  if (keys === undefined || (Array.isArray(keys) && keys.length === 0)) return [];
  if (!Array.isArray(keys)) fail("invalid_role_keys");
  for (const key of keys) {
    let type = null;
    try {
      type = crypto.createPublicKey({ key: Buffer.from(key.spki, "base64"), format: "der", type: "spki" }).asymmetricKeyType;
    } catch { /* refus ci-dessous */ }
    if (!key || Object.keys(key).length !== 2 || !/^[a-z0-9-]{1,32}$/.test(key.id) || type !== "ed25519") fail("invalid_role_keys");
  }
  if (new Set(keys.map((key) => key.id)).size !== keys.length) fail("invalid_role_keys");
  return keys;
}

export function verifyEnvelope(line, { keys, repository, promptSha256, now }) {
  const match = /^FACTORY_ROLE_ENVELOPE=v1\.([A-Za-z0-9_-]{1,4096})\.([A-Za-z0-9_-]{86})$/.exec(line);
  if (!match || b64url(Buffer.from(match[1], "base64url")) !== match[1] || b64url(Buffer.from(match[2], "base64url")) !== match[2]) {
    fail("role_envelope_malformed");
  }
  let payload;
  try {
    payload = JSON.parse(Buffer.from(match[1], "base64url").toString("utf8"));
  } catch {
    fail("role_envelope_malformed");
  }
  if (!payload || typeof payload !== "object" || Array.isArray(payload) || Object.keys(payload).some((key) => !FIELDS.has(key))) {
    fail("role_envelope_malformed");
  }
  const key = checkKeys(keys).find((entry) => entry.id === payload.kid);
  if (!key) fail("role_envelope_unknown_key");
  const publicKey = crypto.createPublicKey({ key: Buffer.from(key.spki, "base64"), format: "der", type: "spki" });
  if (!crypto.verify(null, Buffer.from(DOMAIN + match[1]), publicKey, Buffer.from(match[2], "base64url"))) {
    fail("role_envelope_bad_signature");
  }
  if (payload.v !== 1 || !Object.hasOwn(ROLES, payload.role)) fail("role_envelope_invalid");
  if (payload.repo !== repository) fail("role_envelope_repository_mismatch");
  if (!/^[a-f0-9]{64}$/.test(payload.prompt_sha256 || "") || payload.prompt_sha256 !== promptSha256) fail("role_envelope_prompt_mismatch");
  if (!Number.isSafeInteger(payload.iat) || !Number.isSafeInteger(payload.exp) || payload.iat > now + CLOCK_SKEW ||
      payload.exp <= now || payload.exp - payload.iat > MAX_LIFETIME) {
    fail("role_envelope_expired");
  }
  if (!/^[a-f0-9]{32}$/.test(payload.nonce || "") || !["text/strong", "code/frontier"].includes(payload.model)) {
    fail("role_envelope_invalid");
  }
  if (payload.ticket !== undefined && payload.ticket !== null && !/^[A-Z]{2,10}-[0-9]{1,6}$/.test(payload.ticket)) {
    fail("role_envelope_invalid");
  }
  const needs = new Set(ROLES[payload.role].needs);
  const checks = { pr: (v) => Number.isSafeInteger(v) && v > 0, head: (v) => SHA.test(v), base: (v) => SHA.test(v), head_ref: validHeadRef };
  for (const [field, valid] of Object.entries(checks)) {
    const present = payload[field] !== undefined && payload[field] !== null;
    if (needs.has(field) ? !present || !valid(payload[field]) : present) fail("role_envelope_invalid");
  }
  return { ...payload, sha256: sha256(line) };
}

function args(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i += 2) {
    if (!argv[i].startsWith("--") || argv[i + 1] === undefined) usage();
    out[argv[i].slice(2)] = argv[i + 1];
  }
  return out;
}

function usage() {
  process.stderr.write("usage: role-envelope.mjs verify --task-file F --task-id ID --keys F --repo R --now N | sign --payload F --prompt-rest F --key PEM\n");
  process.exit(2);
}

// Point d'entrée : chemins réels comparés (lien symbolique, espace dans le chemin), jamais l'URL brute.
function isMain() {
  try {
    return fs.realpathSync(process.argv[1] || "") === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isMain()) {
  const [mode, ...rest] = process.argv.slice(2);
  const opt = args(rest);
  if (mode === "verify") {
    if (!opt["task-file"] || !opt["task-id"] || !opt.keys || !opt.repo || !/^[0-9]+$/.test(opt.now || "")) usage();
    try {
      const parsed = parseTaskFile(fs.readFileSync(opt["task-file"], "utf8"), opt["task-id"]);
      const keys = JSON.parse(fs.readFileSync(opt.keys, "utf8"));
      const envelope = verifyEnvelope(parsed.line, { keys, repository: opt.repo, promptSha256: parsed.promptSha256, now: Number(opt.now) });
      process.stdout.write(JSON.stringify({ ok: true, envelope }) + "\n");
    } catch (error) {
      process.stdout.write(JSON.stringify({ ok: false, reason: error.message }) + "\n");
      process.exit(1);
    }
  } else if (mode === "sign") {
    if (!opt.payload || !opt["prompt-rest"] || !opt.key) usage();
    const payload = JSON.parse(fs.readFileSync(opt.payload, "utf8"));
    payload.prompt_sha256 = sha256(fs.readFileSync(opt["prompt-rest"], "utf8"));
    process.stdout.write(signEnvelope(payload, crypto.createPrivateKey(fs.readFileSync(opt.key))) + "\n");
  } else {
    usage();
  }
}
