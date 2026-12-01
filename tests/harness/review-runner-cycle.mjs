// PLT-683 (lot 5b) : runCycle de scripts/optio/review-runner.mjs avec entrées-sorties factices (aucun réseau).
// Appelé par optio-review-runner-test.sh : node review-runner-cycle.mjs <racine du dépôt>. Sortie : une ligne PASS ou une exception.
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { runCycle } from "../../scripts/optio/review-runner.mjs";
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

function world({ tamperStore = false, noFinish = false, tamperPod = false, log } = {}) {
  const calls = { configMaps: 0, jobs: 0, published: [] };
  let stored;
  let prepared;
  return { calls, deps: {
    now: () => NOW, release, policy, keys, max: 1,
    github: { candidates: async () => [candidate], published: async () => [], loadPr: async () => ({ ...candidate, repo: "SmadjaPaul/kube-ops", head_sha: H, merge_base: M }),
      publish: async (repo, number, review) => { calls.published.push({ repo, number, review }); } },
    kube: {
      listJobs: async () => ({ items: [] }),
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
console.log("REVIEW_RUNNER_CYCLE=PASS cases=7");
