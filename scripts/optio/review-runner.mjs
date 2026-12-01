#!/usr/bin/env node
// PLT-676 (option B, lot 2b) : décisions déterministes du runner des revues Pi, sans modèle.
//
// Le runner (CronJob review-runner, namespace factory-review-control) enchaîne, pour chaque PR :
//   1. plan     : choisir les PR à relire (factory, prêtes, checks verts, aucun Job pour cette tête) ;
//   2. bundle   : relire la ConfigMap du paquet créée (immuable, nom et empreinte recalculés, clés) ;
//   3. proof    : prouver le pod du Job (créé par ce Job, spécification identique au rendu, réussi) ;
//   4. publish  : décider la revue GitHub à publier à partir du journal du pod.
// Chaque étape est une fonction pure sur des lectures fournies ; ce module ne fait aucun appel
// réseau. `run` (lot 5b) les enchaîne par `runCycle`, dont toutes les entrées-sorties sont injectées
// (tests sans réseau) ; les vraies (GitHub, Kubernetes, git, signature) vivent dans review-runner-io.mjs.
// Sans les Secrets montés par la PR d'activation, `run` refuse (code 3) : le CronJob échoue fermé.
//
// Usage : node review-runner.mjs <plan|bundle|proof|publish> --input FICHIER
//   L'entrée JSON porte les champs de la fonction (voir chaque export). Sortie JSON sur stdout.
// Codes : 0 décision positive (à relire, paquet valide, PROVEN, revue à publier), 1 refus motivé,
//         2 usage ou entrée illisible, 3 run : Secret absent (échec fermé), 4 run : une revue en erreur.
import crypto from "node:crypto";
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import { verifyEnvelope } from "./role-envelope.mjs";
import { checkVerdictRecord } from "./review-verdict-check.mjs";
import { reviewJobName, reviewScope, registryEntry, mergeRegistry, REGISTRY_TTL_S } from "./review-runner-lib.mjs";
export { reviewJobName, reviewScope, registryEntry, mergeRegistry, REGISTRY_TTL_S };

export const MARKER = "FACTORY_REVIEW_VERDICT=";
const SHA40 = /^[0-9a-f]{40}$/;
const BUNDLE_KEYS = ["pr.diff", "task.md", "trusted-AGENTS.md", "trusted-CLAUDE.md"];
const sha256 = (value) => crypto.createHash("sha256").update(value, "utf8").digest("hex");

// Empreinte d'un paquet : identique à review-bundle-render.sh.
export function bundleDigest(data) {
  return sha256(Object.keys(data).sort().map((key) => key + "\0" + sha256(data[key])).join("\n"));
}

// 1. PR à relire. Une PR par (dépôt, numéro, tête) ; jamais deux Jobs pour la même tête ; au plus `max`.
export function planReviews({ candidates, jobs, published, policy, release, max = 2 }) {
  if (!Array.isArray(candidates) || !Array.isArray(jobs?.items) || !Array.isArray(published) || !policy?.base) {
    throw new Error("candidates, jobs.items, published and policy.base are required");
  }
  // Têtes déjà relues : Jobs encore présents, et revues déjà publiées (les Jobs disparaissent après 24 h).
  const done = new Set(published.map((entry) => String(entry).toLowerCase()));
  const scope = reviewScope(policy);
  const workers = scope.authors;
  const names = new Set((jobs.items || []).map((job) => job.metadata?.name));
  const repos = new Map(release.repos.map((repo) => [repo.name.toLowerCase(), repo]));
  const owner = release.owner.toLowerCase();
  const started = new Set((jobs.items || []).map((job) => {
    const labels = job.metadata?.labels || {};
    return labels["factory.review/pr"] + "@" + labels["factory.review/head"];
  }));
  const chosen = [];
  const skipped = [];
  const seen = new Set();
  for (const pr of candidates) {
    const key = String(pr.repo).toLowerCase() + "#" + pr.number + "@" + pr.head_sha;
    const duplicate = seen.has(key);
    seen.add(key);
    const [prOwner, name] = String(pr.repo || "").toLowerCase().split("/");
    const why =
      prOwner !== owner || !repos.has(name) ? "unknown_repo"
        : repos.get(name).factory_merge !== "policy" ? "pr_only"
          : !workers.has(String(pr.author || "").toLowerCase()) ? "not_factory_author"
            : !scope.prefixes.some((prefix) => String(pr.head_ref || "").startsWith(prefix)) ? "not_factory_branch"
              : String(pr.head_repo || "").toLowerCase() !== String(pr.repo).toLowerCase() ? "fork"
                : duplicate ? "duplicate_candidate"
                : pr.state !== "open" ? "not_open"
                  : pr.base_ref !== policy.base ? "wrong_base"
                : pr.draft !== false ? "draft"
                  : !SHA40.test(String(pr.head_sha || "")) || !SHA40.test(String(pr.merge_base || "")) ? "invalid_sha"
                    : pr.checks_green !== true ? "checks_not_green"
                      : started.has(pr.number + "@" + pr.head_sha) ||
                        names.has(reviewJobName(pr.repo, pr.number, pr.head_sha)) ? "already_started"
                        : done.has(String(pr.repo).toLowerCase() + "#" + pr.number + "@" + pr.head_sha) ? "already_reviewed"
                        : null;
    if (why) skipped.push({ repo: pr.repo, number: pr.number, reason: why });
    else if (chosen.length >= max) skipped.push({ repo: pr.repo, number: pr.number, reason: "pass_limit" });
    else chosen.push({ repo: String(pr.repo).toLowerCase(), number: pr.number, head: pr.head_sha, merge_base: pr.merge_base });
  }
  return { reviews: chosen, skipped };
}

// 2. ConfigMap relue après création : immuable, clés autorisées, nom et annotation = empreinte recalculée.
export function checkBundle({ configMap, expectedSha }) {
  if (!/^[0-9a-f]{64}$/.test(String(expectedSha))) throw new Error("expectedSha required");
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

// Comparaison complète, défauts du serveur retirés par une liste FERMÉE : tout autre champ (args,
// lifecycle, sondes, items de ConfigMap, subPath, hostAliases…) compte.
const POD_DEFAULTS = ["nodeName", "schedulerName", "dnsPolicy", "terminationGracePeriodSeconds", "tolerations",
  "priority", "preemptionPolicy", "serviceAccount"];
const CONTAINER_DEFAULTS = ["terminationMessagePath", "terminationMessagePolicy", "imagePullPolicy"];
const JOB_DEFAULTS = ["selector", "manualSelector", "completions", "parallelism", "completionMode", "suspend",
  "podReplacementPolicy"];
const TEMPLATE_LABEL_DEFAULTS = ["batch.kubernetes.io/controller-uid", "batch.kubernetes.io/job-name", "controller-uid", "job-name"];
const canonical = (value) => Array.isArray(value) ? value.map(canonical)
  : value && typeof value === "object" ? Object.fromEntries(Object.keys(value).sort().map((key) => [key, canonical(value[key])]))
    : value;
const same = (a, b) => JSON.stringify(canonical(a)) === JSON.stringify(canonical(b));
const without = (object, keys) => Object.fromEntries(Object.entries(object || {}).filter(([key]) => !keys.includes(key)));
export function normalPodSpec(spec) {
  const out = without(spec, POD_DEFAULTS);
  for (const kind of ["containers", "initContainers", "ephemeralContainers"]) {
    if (out[kind]) out[kind] = out[kind].map((container) => without(container, CONTAINER_DEFAULTS));
  }
  return out;
}
const normalJobSpec = (spec) => ({ ...without(spec, [...JOB_DEFAULTS, "template"]),
  template: { metadata: { labels: without(spec?.template?.metadata?.labels, TEMPLATE_LABEL_DEFAULTS) },
    spec: normalPodSpec(spec?.template?.spec) } });

// 3. Preuve propre au Job : le Job relu est celui que le runner a créé (UID retourné à la création), il est
//    identique au rendu ; le pod relu appartient à ce Job, sa spécification est celle du rendu, il a réussi
//    une seule fois.
export function proveJob({ job, pod, expected, expectedUid, configMap }) {
  if (!job || !pod || !expected || typeof expectedUid !== "string" || !expectedUid || !configMap) {
    throw new Error("job, pod, expected, expectedUid and configMap are required");
  }
  const reasons = [];
  const no = (code) => reasons.push(code);
  // Le runner reste seul garant du diff et des consignes : le paquet relu au moment de la preuve doit
  // avoir l'empreinte que le Job a reçue (annotation et FACTORY_BUNDLE_SHA256 du rendu).
  const expectedSha = expected.metadata.annotations["factory.review/bundle-sha256"];
  const bundle = checkBundle({ configMap, expectedSha });
  if (!bundle.valid) no("bundle_" + "changed");
  if (job.metadata?.name !== expected.metadata.name || job.metadata?.namespace !== "factory-review") no("job_identity");
  if (job.metadata?.uid !== expectedUid) no("job_uid");
  if (!same(normalJobSpec(job.spec), normalJobSpec(expected.spec))) no("job_spec_changed");
  if (!same(job.metadata?.annotations, expected.metadata.annotations)) no("job_annotations");
  const owners = pod.metadata?.ownerReferences || [];
  if (owners.length !== 1 || owners[0].kind !== "Job" || owners[0].name !== expected.metadata.name || owners[0].uid !== expectedUid) {
    no("pod_not_owned");
  }
  if (!same(normalPodSpec(pod.spec), normalPodSpec(expected.spec.template.spec))) no("pod_spec_differs");
  const statuses = pod.status?.containerStatuses || [];
  if (pod.status?.phase !== "Succeeded" || statuses.length !== 1 || statuses[0].restartCount !== 0 ||
      statuses[0].state?.terminated?.exitCode !== 0) no("pod_not_succeeded");
  if ((job.status?.succeeded ?? 0) !== 1 || (job.status?.failed ?? 0) !== 0) no("job_not_succeeded");
  return { status: reasons.length === 0 ? "PROVEN" : "NOT_PROVEN", jobUid: job.metadata?.uid ?? null,
    podStartedAt: pod.status?.startTime ?? null, podFinishedAt: statuses[0]?.state?.terminated?.finishedAt ?? null,
    reasons: [...new Set(reasons)] };
}

// 4. Revue à publier. Préalables : preuve PROVEN de ce Job (UID), enveloppe signée relue dans le paquet,
//    PR relue (ouverte, même base, même tête, même merge-base). Une seule ligne de verdict dans le journal du
//    pod prouvé, jugée par le contrat complet (checkVerdictRecord), datée entre le démarrage et la fin du pod.
const SKEW_MS = 60 * 1000;
export function publishDecision({ log, taskMd, keys, now, jobName, expectedUid, mergeBase, proof, pr, policyBase }) {
  const need = (cond, what) => { if (!cond) throw new Error(what + " required"); };
  need(typeof log === "string", "log");
  need(typeof taskMd === "string", "taskMd");
  need(Array.isArray(keys) && keys.length > 0, "keys");
  need(Number.isSafeInteger(now), "now");
  need(typeof jobName === "string" && jobName, "jobName");
  need(typeof expectedUid === "string" && expectedUid, "expectedUid");
  need(SHA40.test(String(mergeBase)), "mergeBase");
  need(proof && typeof proof === "object", "proof");
  need(pr && typeof pr === "object" && SHA40.test(String(pr.head_sha)) && SHA40.test(String(pr.merge_base)), "pr");
  need(typeof policyBase === "string" && policyBase, "policyBase");
  const no = (reason) => ({ publish: false, reason });
  if (proof.status !== "PROVEN" || proof.jobUid !== expectedUid) return no("job_not_proven");
  // Enveloppe : première ligne du paquet, signature, rôle et empreinte du reste vérifiés.
  const newline = taskMd.indexOf("\n");
  const line = newline < 0 ? taskMd : taskMd.slice(0, newline);
  let envelope;
  try {
    envelope = verifyEnvelope(line, { keys, repository: String(pr.repo || "").toLowerCase(), now,
      promptSha256: crypto.createHash("sha256").update(newline < 0 ? "" : taskMd.slice(newline + 1)).digest("hex") });
  } catch (error) {
    return no("envelope_" + error.message);
  }
  if (envelope.role !== "pr-reviewer" || envelope.pr !== pr.number) return no("envelope_not_for_this_pr");
  if (pr.state !== "open" || pr.base_ref !== policyBase) return no("pr_not_open_on_base");
  if (pr.head_sha !== envelope.head) return no("head_moved");
  // Merge-base enregistrée à la création du Job (annotation, FACTORY_REVIEW_MERGE_BASE) : la PR relue doit
  // l'avoir encore ; l'enveloppe signe la base de la branche, pas la merge-base.
  if (envelope.base !== mergeBase) return no("envelope_base_not_merge_base");
  if (pr.merge_base !== mergeBase) return no("base_moved");
  const lines = log.split("\n").map((entry) => entry.replace(/\r$/, "")).filter((entry) => entry.startsWith(MARKER));
  if (lines.length !== 1) return no("verdict_count");
  let record;
  try {
    record = JSON.parse(lines[0].slice(MARKER.length));
  } catch {
    return no("verdict_malformed");
  }
  const code = checkVerdictRecord(record, { taskId: jobName, envelope, headSha: pr.head_sha, mergeBase });
  if (code !== null && code !== "verdict_not_approve") return no(code);
  const reviewedAt = Date.parse(record.reviewed_at);
  const startedAt = Date.parse(proof.podStartedAt);
  const finishedAt = Date.parse(proof.podFinishedAt);
  if (![reviewedAt, startedAt, finishedAt].every(Number.isFinite) || reviewedAt < startedAt ||
      reviewedAt > finishedAt + SKEW_MS || reviewedAt > now * 1000 + SKEW_MS) return no("verdict_out_of_window");
  const event = code === null ? "APPROVE" : record.verdict === "request_changes" ? "REQUEST_CHANGES" : "COMMENT";
  return { publish: true, event, commit_id: pr.head_sha, body: "Revue Pi (Job " + jobName + ")\n\n" + lines[0] };
}

// 6. Un passage. Par PR choisie : paquet, ConfigMap relue, Job créé (UID retenu), attente, preuve, décision,
//    publication. Une erreur sur une PR n'arrête pas les autres ; rien n'est publié sans preuve PROVEN.
//    `d` : { now(), release, policy, keys, max, github:{candidates(), published(), loadPr(repo,n), publish(repo,n,review)},
//    kube:{listJobs(), createConfigMap(cm), getConfigMap(name), createJob(job), waitFinished(name)},
//    prepare(choice) -> {configMap, sha, envelope}, renderJob(choice, envelope, sha) -> Job }.
export async function runCycle(d) {
  const [candidates, published, jobs] = await Promise.all([d.github.candidates(), d.github.published(), d.kube.listJobs()]);
  const plan = planReviews({ candidates, jobs, published, policy: d.policy, release: d.release, max: d.max });
  const results = [];
  for (const choice of plan.reviews) {
    const id = choice.repo + "#" + choice.number + "@" + choice.head;
    const done = (outcome, reason) => results.push({ review: id, outcome, ...(reason ? { reason } : {}) });
    try {
      const { configMap, sha, envelope } = await d.prepare(choice);
      await d.kube.createConfigMap(configMap);
      const stored = await d.kube.getConfigMap(configMap.metadata.name);
      const bundle = checkBundle({ configMap: stored, expectedSha: sha });
      if (!bundle.valid) { done("refused", bundle.reasons.join(",")); continue; }
      const expected = await d.renderJob(choice, envelope, sha);
      const created = await d.kube.createJob(expected);
      const uid = created?.metadata?.uid;
      if (typeof uid !== "string" || !uid) { done("refused", "job_uid_missing"); continue; }
      const finished = await d.kube.waitFinished(expected.metadata.name);
      if (!finished) { done("pending", "job_not_finished"); continue; }
      const proof = proveJob({ job: finished.job, pod: finished.pod, expected, expectedUid: uid,
        configMap: await d.kube.getConfigMap(configMap.metadata.name) });
      const pr = await d.github.loadPr(choice.repo, choice.number);
      const decision = publishDecision({ log: finished.log, taskMd: stored.data["task.md"], keys: d.keys, now: d.now(),
        jobName: expected.metadata.name, expectedUid: uid, mergeBase: choice.merge_base, proof, pr, policyBase: d.policy.base });
      if (!decision.publish) { done("not_published", decision.reason || proof.reasons.join(",") || "no_decision"); continue; }
      await d.github.publish(choice.repo, choice.number, decision);
      if (decision.event === "APPROVE" && d.registry) {
        // Après publication seulement. Un échec ici n'annule pas la revue publiée : il est compté en erreur (code 4).
        try {
          await d.registry.record(registryEntry({ repo: choice.repo, number: choice.number, head: choice.head,
            mergeBase: choice.merge_base, jobName: expected.metadata.name, envelope, now: d.now() }));
        } catch (error) {
          done("error", "registry: " + String(error.message).slice(0, 160));
          continue;
        }
      }
      done("published:" + decision.event);
    } catch (error) {
      done("error", String(error.message).slice(0, 200));
    }
  }
  return { reviews: results, skipped: plan.skipped };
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
  if (mode === "run") {
    // Import tardif : les modes purs n'ont besoin ni de réseau ni de Secret.
    const { buildDeps, MissingSecret } = await import("./review-runner-io.mjs");
    let deps;
    try {
      deps = buildDeps(process.env);
    } catch (error) {
      fail(error instanceof MissingSecret ? 3 : 2, (error instanceof MissingSecret ? "MISSING_SECRET: " : "run: ") + error.message);
    }
    const out = await runCycle(deps);
    process.stdout.write(JSON.stringify(out) + "\n");
    process.exit(out.reviews.some((entry) => entry.outcome === "error") ? 4 : 0);
  }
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
    // Aiguillage explicite : jamais d'appel par un nom venu de l'entrée.
    switch (mode) {
      case "plan": out = planReviews(input); break;
      case "bundle": out = checkBundle(input); break;
      case "proof": out = proveJob(input); break;
      default: out = publishDecision(input);
    }
  } catch (error) {
    fail(2, "invalid input: " + error.message);
  }
  process.stdout.write(JSON.stringify(out) + "\n");
  const positive = mode === "plan" ? out.reviews.length > 0 : mode === "bundle" ? out.valid
    : mode === "proof" ? out.status === "PROVEN" : out.publish;
  process.exit(positive ? 0 : 1);
}
