#!/usr/bin/env node
// PLT-676 (option B, lot 2b) : décisions déterministes du runner des revues Pi, sans modèle.
//
// Le runner (CronJob review-runner, namespace factory-review-control) enchaîne, pour chaque PR :
//   1. plan     : choisir les PR à relire (factory, prêtes, checks verts, aucun Job pour cette tête) ;
//   2. bundle   : relire la ConfigMap du paquet créée (immuable, nom et empreinte recalculés, clés) ;
//   3. proof    : prouver le pod du Job (créé par ce Job, spécification identique au rendu, réussi) ;
//   4. publish  : décider la revue GitHub à publier à partir du journal du pod.
// Chaque étape est une fonction pure sur des lectures fournies ; ce module ne fait aucun appel
// réseau. L'enchaînement réel (jetons, API GitHub et Kubernetes) arrive avec l'activation (lot 5) :
// `run` refuse en attendant (code 3), le CronJob suspendu échouerait donc fermé.
//
// Usage : node review-runner.mjs <plan|bundle|proof|publish> --input FICHIER
//   L'entrée JSON porte les champs de la fonction (voir chaque export). Sortie JSON sur stdout.
// Codes : 0 décision positive (à relire, paquet valide, PROVEN, revue à publier), 1 refus motivé,
//         2 usage ou entrée illisible, 3 run non câblé.
import crypto from "node:crypto";
import fs from "node:fs";
import { fileURLToPath } from "node:url";

export const MARKER = "FACTORY_REVIEW_VERDICT=";
const SHA40 = /^[0-9a-f]{40}$/;
const BUNDLE_KEYS = ["pr.diff", "task.md", "trusted-AGENTS.md", "trusted-CLAUDE.md"];
const sha256 = (value) => crypto.createHash("sha256").update(value, "utf8").digest("hex");

// Empreinte d'un paquet : identique à review-bundle-render.sh.
export function bundleDigest(data) {
  return sha256(Object.keys(data).sort().map((key) => key + "\0" + sha256(data[key])).join("\n"));
}

// 1. PR à relire. Une PR par (dépôt, numéro, tête) ; jamais deux Jobs pour la même tête ; au plus `max`.
export function planReviews({ candidates, jobs, policy, release, max = 2 }) {
  const workers = new Set(policy.workers.map((login) => login.toLowerCase()));
  const repos = new Map(release.repos.map((repo) => [repo.name.toLowerCase(), repo]));
  const owner = release.owner.toLowerCase();
  const started = new Set((jobs.items || []).map((job) => {
    const labels = job.metadata?.labels || {};
    return labels["factory.review/pr"] + "@" + labels["factory.review/head"];
  }));
  const chosen = [];
  const skipped = [];
  for (const pr of candidates) {
    const [prOwner, name] = String(pr.repo || "").toLowerCase().split("/");
    const why =
      prOwner !== owner || !repos.has(name) ? "unknown_repo"
        : repos.get(name).factory_merge !== "policy" ? "pr_only"
          : !workers.has(String(pr.author || "").toLowerCase()) ? "not_factory_author"
            : !String(pr.head_ref || "").startsWith(policy.branch_prefix) ? "not_factory_branch"
              : String(pr.head_repo || "").toLowerCase() !== String(pr.repo).toLowerCase() ? "fork"
                : pr.draft !== false ? "draft"
                  : !SHA40.test(String(pr.head_sha || "")) || !SHA40.test(String(pr.merge_base || "")) ? "invalid_sha"
                    : pr.checks_green !== true ? "checks_not_green"
                      : started.has(pr.number + "@" + pr.head_sha) ? "already_started"
                        : null;
    if (why) skipped.push({ repo: pr.repo, number: pr.number, reason: why });
    else if (chosen.length >= max) skipped.push({ repo: pr.repo, number: pr.number, reason: "pass_limit" });
    else chosen.push({ repo: String(pr.repo).toLowerCase(), number: pr.number, head: pr.head_sha, base: pr.merge_base });
  }
  return { reviews: chosen, skipped };
}

// 2. ConfigMap relue après création : immuable, clés autorisées, nom et annotation = empreinte recalculée.
export function checkBundle({ configMap, expectedSha }) {
  const reasons = [];
  const data = configMap?.data;
  if (!data || typeof data !== "object") return { valid: false, reasons: ["bundle_unreadable"] };
  const sha = bundleDigest(data);
  if (configMap.immutable !== true) reasons.push("bundle_mutable");
  if (configMap.binaryData) reasons.push("bundle_binary_data");
  if (Object.keys(data).some((key) => !BUNDLE_KEYS.includes(key)) || !data["pr.diff"] || !data["task.md"]) reasons.push("bundle_keys");
  if (sha !== expectedSha) reasons.push("bundle_digest");
  if (configMap.metadata?.annotations?.["factory.review/bundle-sha256"] !== sha) reasons.push("bundle_annotation");
  if (configMap.metadata?.name !== "review-bundle-" + sha.slice(0, 16)) reasons.push("bundle_name");
  if (configMap.metadata?.namespace !== "factory-review") reasons.push("bundle_namespace");
  return { valid: reasons.length === 0, sha, reasons };
}

const pick = (spec) => ({
  serviceAccountName: spec.serviceAccountName,
  automountServiceAccountToken: spec.automountServiceAccountToken,
  enableServiceLinks: spec.enableServiceLinks,
  hostNetwork: spec.hostNetwork ?? false, hostPID: spec.hostPID ?? false, hostIPC: spec.hostIPC ?? false,
  dnsConfig: spec.dnsConfig,
  securityContext: spec.securityContext,
  volumes: (spec.volumes || []).map((volume) => ({ name: volume.name, configMap: volume.configMap?.name ?? null,
    emptyDir: volume.emptyDir ? (volume.emptyDir.sizeLimit ?? null) : null, other: Object.keys(volume).filter((key) => !["name", "configMap", "emptyDir"].includes(key)) })),
  initContainers: (spec.initContainers || []).length,
  ephemeralContainers: (spec.ephemeralContainers || []).length,
  containers: (spec.containers || []).map((c) => ({ name: c.name, image: c.image, command: c.command, env: c.env || [],
    envFrom: c.envFrom || [], securityContext: c.securityContext,
    volumeMounts: (c.volumeMounts || []).map((m) => ({ name: m.name, mountPath: m.mountPath, readOnly: m.readOnly === true })) })),
});
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

// 3. Preuve propre au Job : le pod relu appartient à ce Job, sa spécification est celle du rendu, il a réussi
//    une seule fois. Le Job relu doit lui-même être identique au rendu (personne ne l'a remplacé).
export function proveJob({ job, pod, expected }) {
  const reasons = [];
  const no = (code) => reasons.push(code);
  if (job?.metadata?.name !== expected.metadata.name || job?.metadata?.namespace !== "factory-review") no("job_identity");
  if (!same(pick(job?.spec?.template?.spec || {}), pick(expected.spec.template.spec))) no("job_spec_changed");
  for (const key of ["factory.review/nonce", "factory.review/bundle-sha256", "factory.review/base"]) {
    if (job?.metadata?.annotations?.[key] !== expected.metadata.annotations[key]) no("job_annotations");
  }
  const owners = pod?.metadata?.ownerReferences || [];
  if (owners.length !== 1 || owners[0].kind !== "Job" || owners[0].name !== job?.metadata?.name || owners[0].uid !== job?.metadata?.uid) no("pod_not_owned");
  if (!same(pick(pod?.spec || {}), pick(expected.spec.template.spec))) no("pod_spec_differs");
  const statuses = pod?.status?.containerStatuses || [];
  if (pod?.status?.phase !== "Succeeded" || statuses.length !== 1 || statuses[0].restartCount !== 0 ||
      statuses[0].state?.terminated?.exitCode !== 0) no("pod_not_succeeded");
  if ((job?.status?.succeeded ?? 0) !== 1 || (job?.status?.failed ?? 0) !== 0) no("job_not_succeeded");
  return { status: reasons.length === 0 ? "PROVEN" : "NOT_PROVEN", reasons: [...new Set(reasons)] };
}

// 4. Revue à publier. Une seule ligne de verdict dans le journal du pod prouvé, liée à ce Job, cette
//    enveloppe, cette tête et cette merge-base, datée après le démarrage du pod, tête encore actuelle.
//    Le contrôle complet du contrat (checkVerdictRecord) est refait par pi-merge.sh avant tout merge.
export function publishDecision({ log, envelope, jobName, currentHead, podStartedAt }) {
  const lines = String(log || "").split("\n").map((line) => line.replace(/\r$/, "")).filter((line) => line.startsWith(MARKER));
  if (lines.length !== 1) return { publish: false, reason: "verdict_count" };
  let record;
  try {
    record = JSON.parse(lines[0].slice(MARKER.length));
  } catch {
    return { publish: false, reason: "verdict_malformed" };
  }
  if (!record || typeof record !== "object" || Array.isArray(record)) return { publish: false, reason: "verdict_malformed" };
  if (record.task_id !== jobName) return { publish: false, reason: "verdict_task_mismatch" };
  if (record.repo !== envelope.repo || record.pr !== envelope.pr || record.envelope_sha256 !== envelope.sha256 ||
      record.envelope_nonce !== envelope.nonce) return { publish: false, reason: "verdict_envelope_mismatch" };
  if (record.head_sha !== envelope.head) return { publish: false, reason: "verdict_head_mismatch" };
  if (record.base_sha !== envelope.base) return { publish: false, reason: "verdict_base_mismatch" };
  if (currentHead !== envelope.head) return { publish: false, reason: "head_moved" };
  const reviewedAt = Date.parse(record.reviewed_at);
  const startedAt = Date.parse(podStartedAt);
  if (!Number.isFinite(reviewedAt) || !Number.isFinite(startedAt) || reviewedAt < startedAt) return { publish: false, reason: "verdict_before_start" };
  const event = record.verdict === "approve" ? "APPROVE" : record.verdict === "request_changes" ? "REQUEST_CHANGES"
    : record.verdict === "abstain" ? "COMMENT" : null;
  if (!event) return { publish: false, reason: "verdict_malformed" };
  return { publish: true, event, commit_id: envelope.head, body: "Revue Pi (Job " + jobName + ")\n\n" + lines[0] };
}

function isMain() {
  try {
    return fs.realpathSync(process.argv[1] || "") === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isMain()) {
  const [mode, flag, file, ...rest] = process.argv.slice(2);
  const fail = (code, message) => {
    process.stderr.write("review-runner: " + message + "\n");
    process.exit(code);
  };
  if (mode === "run") fail(3, "NOT_WIRED: l'enchaînement réel arrive avec l'activation (lot 5)");
  if (!["plan", "bundle", "proof", "publish"].includes(mode) || flag !== "--input" || !file || rest.length) {
    fail(2, "usage: review-runner.mjs <plan|bundle|proof|publish> --input FILE");
  }
  let input;
  try {
    input = JSON.parse(fs.readFileSync(file, "utf8"));
  } catch {
    fail(2, "unreadable input " + file);
  }
  let out;
  try {
    out = { plan: planReviews, bundle: checkBundle, proof: proveJob, publish: publishDecision }[mode](input);
  } catch (error) {
    fail(2, "invalid input: " + error.message);
  }
  process.stdout.write(JSON.stringify(out) + "\n");
  const positive = mode === "plan" ? out.reviews.length > 0 : mode === "bundle" ? out.valid
    : mode === "proof" ? out.status === "PROVEN" : out.publish;
  process.exit(positive ? 0 : 1);
}
