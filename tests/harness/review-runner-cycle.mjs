// PLT-683 (lot 5b) : runCycle de scripts/optio/review-runner.mjs avec entrées-sorties factices (aucun réseau).
// Appelé par optio-review-runner-test.sh : node review-runner-cycle.mjs <racine du dépôt>. Sortie : une ligne PASS ou une exception.
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { runCycle, planReviews, reviewJobName, mergeRegistry } from "../../scripts/optio/review-runner.mjs";
import { signEnvelope } from "../../scripts/optio/role-envelope.mjs";

const root = path.resolve(process.argv[2]);
const optio = (name) => path.join(root, "scripts/optio", name);
const release = JSON.parse(fs.readFileSync(optio("pi-release.json"), "utf8"));
const policy = JSON.parse(fs.readFileSync(optio("pi-merge-policy.json"), "utf8"));
const H = "1".repeat(40);
const M = "4".repeat(40);
const NOW = 1796083200 + 1200; // 2026-12-01T00:20:00Z
const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
const keys = [{ id: "review-runner-1", spki: publicKey.export({ type: "spki", format: "der" }).toString("base64") }];
const PROMPT = "Consigne de revue.";
const sha = (v) => crypto.createHash("sha256").update(v).digest("hex");
const candidate = { repo: "SmadjaPaul/kube-ops", number: 1, head_sha: H, merge_base: M, author: policy.workers[0], head_ref: "optio/t",
  head_repo: "SmadjaPaul/kube-ops", state: "open", base_ref: "main", draft: false, checks_green: true };

function prepare() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "cycle-"));
  const envelope = signEnvelope({ v: 1, kid: "review-runner-1", role: "pr-reviewer", repo: "smadjapaul/kube-ops", pr: 1, head: H, base: M,
    model: "text/strong", iat: NOW - 1260, exp: NOW + 3600, nonce: "0123456789abcdef0123456789abcdef", prompt_sha256: sha(PROMPT) }, privateKey);
  fs.writeFileSync(path.join(dir, "pr.diff"), "diff --git a/x b/x\n");
  fs.writeFileSync(path.join(dir, "task.md"), envelope + "\n" + PROMPT);
  const configMap = JSON.parse(execFileSync("bash", [optio("review-bundle-render.sh"), "--dir", dir], { encoding: "utf8" }));
  fs.rmSync(dir, { recursive: true });
  return { configMap, sha: configMap.metadata.annotations["factory.review/bundle-sha256"], envelope };
}
const renderJob = (choice, envelope, bundleSha) => JSON.parse(execFileSync("bash", [optio("review-job-render.sh"), "--release", optio("pi-release.json"),
  "--repo", choice.repo, "--pr", String(choice.number), "--head", choice.head, "--base", choice.merge_base, "--envelope", envelope,
  "--bundle-sha256", bundleSha], { encoding: "utf8" }));

// Job et pod tels que l'API les rend (défauts du serveur de la liste fermée), comme dans le test bash.
function live(expected) {
  const job = structuredClone(expected);
  job.metadata.uid = "u-1";
  job.status = { succeeded: 1 };
  job.spec = { ...job.spec, selector: { matchLabels: { "batch.kubernetes.io/controller-uid": "u-1" } }, completions: 1, parallelism: 1,
    completionMode: "NonIndexed", suspend: false, podReplacementPolicy: "TerminatingOrFailed" };
  job.spec.template.metadata.labels = { ...job.spec.template.metadata.labels, "batch.kubernetes.io/controller-uid": "u-1",
    "batch.kubernetes.io/job-name": job.metadata.name };
  const spec = { ...structuredClone(expected.spec.template.spec), dnsPolicy: "ClusterFirst", terminationGracePeriodSeconds: 30, nodeName: "n1",
    schedulerName: "default-scheduler", serviceAccount: "review-job", priority: 0, preemptionPolicy: "PreemptLowerPriority" };
  spec.containers = spec.containers.map((c) => ({ ...c, terminationMessagePath: "/dev/termination-log", terminationMessagePolicy: "File", imagePullPolicy: "IfNotPresent" }));
  const pod = { metadata: { name: job.metadata.name + "-x1", ownerReferences: [{ kind: "Job", name: job.metadata.name, uid: "u-1" }] }, spec,
    status: { phase: "Succeeded", startTime: "2026-12-01T00:00:00Z", containerStatuses: [{ name: "review", restartCount: 0,
      state: { terminated: { exitCode: 0, finishedAt: "2026-12-01T00:15:00Z" } } }] } };
  return { job, pod };
}
function verdict(jobName, envelope) {
  const record = { schema: "factory.review-verdict/v1", task_id: jobName, repo: "smadjapaul/kube-ops", pr: 1, head_sha: H, base_sha: M,
    envelope_sha256: sha(envelope), envelope_nonce: "0123456789abcdef0123456789abcdef", role: "pr-reviewer", model: "text/strong", harness: "pi",
    bundle_ref: "ghcr.io/x/b@sha256:" + "c".repeat(64), bound_plan_sha: "d".repeat(64), verdict: "approve", blocking: 0, escalate: false,
    escalation_reason: null, findings: [], findings_sha256: "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945", summary: "ok",
    reviewed_at: "2026-12-01T00:10:00Z" };
  return "début\nFACTORY_REVIEW_VERDICT=" + JSON.stringify(record) + "\nfin\n";
}

function world({ tamperStore = false, noFinish = false, tamperPod = false, log, registryFails = false, candidates = [candidate], jobs = [] } = {}) {
  const calls = { configMaps: 0, jobs: 0, published: [], registry: [] };
  let stored;
  let prepared;
  return { calls, deps: {
    now: () => NOW, release, policy, keys, max: 1,
    registry: { record: async (entry) => { if (registryFails) throw new Error("kube registre refuse"); calls.registry.push(entry); } },
    github: { candidates: async () => candidates, published: async () => [], loadPr: async () => ({ ...candidate, repo: "SmadjaPaul/kube-ops", head_sha: H, merge_base: M }),
      publish: async (repo, number, review) => { calls.published.push({ repo, number, review }); } },
    kube: {
      listJobs: async () => ({ items: jobs }),
      createConfigMap: async (cm) => { calls.configMaps += 1; stored = structuredClone(cm); },
      getConfigMap: async () => { const cm = structuredClone(stored); if (tamperStore) cm.data["pr.diff"] = "autre"; return cm; },
      createJob: async (job) => { calls.jobs += 1; return { metadata: { uid: "u-1", name: job.metadata.name } }; },
      waitFinished: async (name) => {
        if (noFinish) return null;
        const { job, pod } = live(world.expected);
        if (tamperPod) pod.spec.containers[0].args = ["--evil"];
        return { job, pod, log: log ?? verdict(name, prepared.envelope) };
      },
    },
    prepare: async (choice) => { prepared = prepare(choice); return prepared; },
    renderJob: async (choice, envelope, bundleSha) => (world.expected = renderJob(choice, envelope, bundleSha)),
  } };
}

let w = world();
let out = await runCycle(w.deps);
assert.deepEqual(out.reviews.map((r) => r.outcome), ["published:APPROVE"], JSON.stringify(out));
assert.equal(w.calls.published.length, 1);
assert.equal(w.calls.published[0].review.commit_id, H);

w = world({ tamperStore: true });
out = await runCycle(w.deps);
assert.match(out.reviews[0].reason, /bundle_digest/);
assert.equal(w.calls.jobs, 0, "aucun Job si le paquet relu diffère");

w = world({ noFinish: true });
out = await runCycle(w.deps);
assert.equal(out.reviews[0].outcome, "pending");
assert.equal(w.calls.published.length, 0);

w = world({ tamperPod: true });
out = await runCycle(w.deps);
assert.equal(out.reviews[0].outcome, "not_published");
assert.equal(w.calls.published.length, 0);

w = world({ log: "pas de verdict\n" });
out = await runCycle(w.deps);
assert.equal(out.reviews[0].reason, "verdict_count");
assert.equal(w.calls.published.length, 0);

w = world();
w.deps.kube.createJob = async () => { throw new Error("kube refuse"); };
out = await runCycle(w.deps);
assert.equal(out.reviews[0].outcome, "error");
assert.equal(w.calls.published.length, 0);

w = world();
w.deps.github.candidates = async () => [];
out = await runCycle(w.deps);
assert.deepEqual(out.reviews, []);
assert.equal(w.calls.configMaps, 0);

// Registre : une entrée au format lu par dispatch.sh, écrite après la publication seulement.
w = world();
await runCycle(w.deps);
assert.equal(w.calls.registry.length, 1);
const entry = w.calls.registry[0];
assert.deepEqual(Object.keys(entry).sort(), ["base_sha", "envelope_nonce", "envelope_sha256", "expires_at", "head", "pr", "repo", "review_task_id"]);
assert.equal(entry.repo, "kube-ops"); assert.equal(entry.pr, 1); assert.equal(entry.head, H); assert.equal(entry.base_sha, M);
assert.equal(entry.review_task_id, reviewJobName("SmadjaPaul/kube-ops", 1, H));
assert.match(entry.envelope_sha256, /^[0-9a-f]{64}$/); assert.equal(entry.envelope_nonce, "0123456789abcdef0123456789abcdef");
assert.equal(entry.expires_at, "2026-12-01T06:20:00Z");
// Registre en échec : la revue reste publiée, le passage est compté en erreur (code 4).
w = world({ registryFails: true });
out = await runCycle(w.deps);
assert.equal(out.reviews[0].outcome, "error"); assert.match(out.reviews[0].reason, /^registry:/); assert.equal(w.calls.published.length, 1);
// Pas d'entrée sans publication.
w = world({ noFinish: true });
await runCycle(w.deps);
assert.equal(w.calls.registry.length, 0);

// Déduplication : (a) un Job du même nom existe déjà (même sans étiquettes) : aucune création ni revue.
w = world({ jobs: [{ metadata: { name: reviewJobName("SmadjaPaul/kube-ops", 1, H), labels: {} } }] });
out = await runCycle(w.deps);
assert.deepEqual(out.reviews, []); assert.equal(out.skipped[0].reason, "already_started");
assert.equal(w.calls.jobs + w.calls.configMaps + w.calls.published.length, 0);
// (b) deux candidats identiques dans un passage : une seule revue.
w = world({ candidates: [candidate, { ...candidate }] });
out = await runCycle(w.deps);
assert.equal(out.reviews.length, 1); assert.equal(out.skipped[0].reason, "duplicate_candidate"); assert.equal(w.calls.jobs, 1);
// (c) lancement concurrent : le serveur répond 409 sur le nom déterministe, rien n'est publié ni enregistré.
w = world();
w.deps.kube.createJob = async () => { throw new Error("kube POST /apis/batch/v1/namespaces/factory-review/jobs -> 409"); };
out = await runCycle(w.deps);
assert.equal(out.reviews[0].outcome, "error"); assert.equal(w.calls.published.length + w.calls.registry.length, 0);
// (d) nom : même (dépôt, PR, tête) = même nom ; autre tête, PR ou dépôt = autre nom.
const n0 = reviewJobName("SmadjaPaul/kube-ops", 1, H);
assert.equal(n0, reviewJobName("smadjapaul/KUBE-OPS", 1, H));
assert.notEqual(n0, reviewJobName("SmadjaPaul/kube-ops", 2, H));
assert.notEqual(n0, reviewJobName("SmadjaPaul/kube-ops", 1, "2".repeat(40)));
assert.notEqual(n0, reviewJobName("SmadjaPaul/agent-harness", 1, H));
// Revue déjà publiée pour cette tête : écartée même sans Job.
const planBase = { candidates: [candidate], jobs: { items: [] }, published: [], policy, release };
assert.equal(planReviews({ ...planBase, published: ["smadjapaul/kube-ops#1@" + H] }).skipped[0].reason, "already_reviewed");
// Périmètre de revue configuré : auteur et branche de review_scope admis, autres refusés ; workers inchangés.
const human = { ...candidate, author: "SmadjaPaul", head_ref: "claude/plt-683-canari" };
assert.equal(planReviews({ ...planBase, candidates: [human] }).reviews.length, 1);
assert.equal(planReviews({ ...planBase, candidates: [{ ...human, head_ref: "feature/x" }] }).skipped[0].reason, "not_factory_branch");
assert.equal(planReviews({ ...planBase, candidates: [{ ...human, author: "inconnu" }] }).skipped[0].reason, "not_factory_author");
assert.equal(planReviews({ ...planBase, candidates: [human], policy: { ...policy, review_scope: undefined } }).skipped[0].reason, "not_factory_author");
// Fusion du registre : expirées retirées, même (dépôt, PR, tête) remplacée, autres gardées.
const e1 = { ...entry, expires_at: "2026-12-01T06:20:00Z" };
const merged = mergeRegistry([{ ...entry, pr: 9, expires_at: "2026-12-01T00:00:00Z" }, { ...entry, pr: 2 }, { ...e1, review_task_id: "ancien" }], e1, NOW);
assert.deepEqual(merged.map((e) => e.pr + ":" + e.review_task_id), ["2:" + entry.review_task_id, "1:" + entry.review_task_id]);
// Dépôts relus : policy ET scope_repos (App installée) ; sans scope_repos, aucun dépôt (échec fermé).
const { reviewableRepos } = await import("../../scripts/optio/review-runner-lib.mjs");
assert.deepEqual(reviewableRepos(release, policy).sort(), ["SmadjaPaul/agent-harness", "SmadjaPaul/kube-ops"]);
assert.deepEqual(reviewableRepos(release, { ...policy, scope_repos: undefined }), []);
assert.deepEqual(reviewableRepos(release, { ...policy, scope_repos: [] }), []);
assert.deepEqual(reviewableRepos(release, { ...policy, scope_repos: ["website", "inconnu"] }), []);
assert.deepEqual(reviewableRepos(release, { ...policy, scope_repos: ["Kube-Ops"] }), ["SmadjaPaul/kube-ops"]);
console.log("REVIEW_RUNNER_CYCLE=PASS cases=26");
