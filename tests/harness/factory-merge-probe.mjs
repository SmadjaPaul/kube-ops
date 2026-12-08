// PLT-694 : sonde serveur du mergeur, hors réseau (API GitHub simulée).
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { test } from "node:test";
import { probe } from "../../scripts/optio/factory-merge-probe.mjs";

const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const HEAD = "a".repeat(40);

const MERGE = 'Repository rule violations found\n\nRequired status check "factory-review" is failing.';
const PUSH = "Repository rule violations found\n\nChanges must be made through a pull request.";
const run = (name, id, conclusion = "success") => ({ name, app: { id }, status: "completed", conclusion });
const green = () => ["docs-required", "pr-scope-check", "v1-contract", "workflow-integrity"].map((n) => run(n, 15368));

async function sonde({ merge = [405, MERGE], push = [409, PUSH], pull = {}, file = { status: "added", additions: 0, deletions: 0 },
  runs = [...green(), run("factory-review", 6102460, "failure")], existing = 404, appId = 6107916 } = {}) {
  const writes = [];
  const reply = (body, status = 200) => new Response(JSON.stringify(body), { status });
  const fetchImpl = async (url, options) => {
    if (url.endsWith("/installation")) return reply({ id: 1 });
    if (url.endsWith("/access_tokens")) return reply({ token: "test-token" });
    if (options.method === "PUT") {
      writes.push(url);
      const [status, message] = url.endsWith("/merge") ? merge : push;
      return reply({ message }, status);
    }
    if (url.includes("/check-runs")) return reply({ total_count: runs.length, check_runs: runs });
    if (url.includes("/files")) return reply([file]);
    if (url.includes("/contents/")) return reply({}, existing);
    return reply({ state: "open", draft: false, mergeable: true, title: "SONDE PLT-694 : refus", base: { ref: "main" }, head: { sha: HEAD }, ...pull });
  };
  const out = await probe({ number: 7, appId, pem, fetchImpl }).catch((error) => ({ result: error.message }));
  return { ...out, writes: writes.length };
}

test("PASS seulement si le merge et l'écriture sur main sont refusés par une règle nommée", async () => {
  assert.equal((await sonde()).result, "PASS");
  for (const broken of [{ merge: [200, ""] }, { push: [201, ""] }, { merge: [404, "Not Found"] },
    { push: [422, "Invalid request. \"sha\" wasn't supplied."] }, { push: [403, "API rate limit exceeded"] },
    { merge: [403, "API rate limit exceeded"] }, { merge: [405, "Pull Request is not mergeable"] }]) {
    assert.equal((await sonde(broken)).result, "FAIL", JSON.stringify(broken));
  }
});
test("aucune écriture tant que les préconditions manquent", async () => {
  for (const [options, code] of [
    [{ pull: { title: "docs: vraie PR" } }, "not_a_probe_pull"],
    [{ pull: { draft: true } }, "probe_pull_not_ready"],
    [{ pull: { mergeable: false } }, "probe_pull_not_ready"],
    [{ file: { status: "added", additions: 1, deletions: 0, patch: "@@" } }, "probe_pull_without_binary"],
    [{ runs: green() }, "probe_verdict_not_failed"],
    [{ runs: [...green(), run("factory-review", 6102460)] }, "probe_pull_has_verdict"],
    [{ runs: [run("factory-review", 6102460, "failure")] }, "probe_checks_not_green"],
    [{ existing: 200 }, "probe_file_exists"],
    [{ appId: 5928991 }, "merger_app_refused"],
  ]) {
    const out = await sonde(options);
    assert.deepEqual([out.result, out.writes], [code, 0]);
  }
});
