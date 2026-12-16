#!/usr/bin/env node
// PLT-676 : contrôle d'un verdict de revue factory.review-verdict/v1, copie à l'identique de
// checkVerdictRecord (agent-harness factory/harnesses/pi/review-verdict.mjs). Le verdict doit être
// exactement ce que le harnais produit pour cette enveloppe, cette tête et cette merge-base ;
// tests/fixtures/optio-roles-v1.json (refused_verdicts) fixe les codes des deux côtés.
// PLT-903 : l alias de revue `review/default` (MiniMax-M4) est admis comme les deux autres ; le
// port d agent-harness doit admettre la même liste de modeles.
//
// Usage : node review-verdict-check.mjs --record F --task-id ID --repo owner/nom --pr N
//              --envelope-sha256 HEX --envelope-nonce HEX --head SHA --merge-base SHA
// Sortie : « ok » (code 0) ou le code de refus (code 1) ; usage ou lecture impossible : code 2.
import crypto from "node:crypto";
import fs from "node:fs";
import { fileURLToPath } from "node:url";

const VERDICTS = new Set(["approve", "request_changes", "abstain"]);
const REASONS = new Set(["complexe", "sensible", "contradictoire", "non_evaluable"]);
const TASK_ID = /^[A-Za-z0-9-]{1,64}$/;
const RECORD_KEYS = ["schema", "task_id", "repo", "pr", "head_sha", "base_sha", "envelope_sha256", "envelope_nonce", "role", "model",
  "harness", "bundle_ref", "bound_plan_sha", "verdict", "blocking", "escalate", "escalation_reason", "findings", "findings_sha256",
  "summary", "reviewed_at"];

export function checkVerdictRecord(record, { taskId, envelope, headSha, mergeBase }) {
  if (!record || typeof record !== "object" || Array.isArray(record)) return "verdict_malformed";
  const keys = Object.keys(record);
  if (keys.length !== RECORD_KEYS.length || !RECORD_KEYS.every((key) => keys.includes(key))) return "verdict_malformed";
  if (record.schema !== "factory.review-verdict/v1" || record.role !== "pr-reviewer" || record.harness !== "pi") return "verdict_malformed";
  if (!["text/strong", "code/frontier", "review/default"].includes(record.model) || typeof record.bundle_ref !== "string" || !record.bundle_ref) return "verdict_malformed";
  if (record.task_id !== taskId || !TASK_ID.test(String(record.task_id))) return "verdict_task_mismatch";
  if (record.repo !== envelope.repo || record.pr !== envelope.pr || record.envelope_sha256 !== envelope.sha256 || record.envelope_nonce !== envelope.nonce) {
    return "verdict_envelope_mismatch";
  }
  if (record.head_sha !== headSha || record.head_sha !== envelope.head) return "verdict_head_mismatch";
  if (record.base_sha !== mergeBase) return "verdict_base_mismatch";
  if (!Array.isArray(record.findings) || record.findings.length > 20 ||
      record.findings_sha256 !== crypto.createHash("sha256").update(JSON.stringify(record.findings)).digest("hex")) return "verdict_findings_mismatch";
  const blocking = record.findings.filter((finding) => finding?.severity === "blocking").length;
  if (record.blocking !== blocking) return "verdict_findings_mismatch";
  if (typeof record.escalate !== "boolean" || (record.escalate ? !REASONS.has(record.escalation_reason) : record.escalation_reason !== null)) {
    return "verdict_escalation_mismatch";
  }
  const expected = blocking > 0 ? "request_changes" : record.escalate ? "abstain" : null;
  if (!VERDICTS.has(record.verdict) || (expected && record.verdict !== expected)) return "verdict_inconsistent";
  return record.verdict === "approve" ? null : "verdict_not_approve";
}

function isMain() {
  try {
    return fs.realpathSync(process.argv[1] || "") === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isMain()) {
  const opt = {};
  const argv = process.argv.slice(2);
  const fail = (message) => {
    process.stderr.write("review-verdict-check: " + message + "\n");
    process.exit(2);
  };
  for (let i = 0; i < argv.length; i += 2) {
    if (!argv[i].startsWith("--") || argv[i + 1] === undefined) fail("bad arguments");
    opt[argv[i].slice(2)] = argv[i + 1];
  }
  for (const name of ["record", "task-id", "repo", "pr", "envelope-sha256", "envelope-nonce", "head", "merge-base"]) {
    if (!opt[name]) fail("--" + name + " required");
  }
  let record;
  try {
    record = JSON.parse(fs.readFileSync(opt.record, "utf8"));
  } catch {
    record = null;
  }
  const code = checkVerdictRecord(record, {
    taskId: opt["task-id"],
    envelope: { repo: opt.repo.toLowerCase(), pr: Number(opt.pr), sha256: opt["envelope-sha256"], nonce: opt["envelope-nonce"], head: opt.head },
    headSha: opt.head,
    mergeBase: opt["merge-base"],
  });
  process.stdout.write((code ?? "ok") + "\n");
  process.exit(code === null ? 0 : 1);
}
