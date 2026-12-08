// PLT-694 : sonde serveur du mergeur, hors réseau (API GitHub simulée).
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { test } from "node:test";
import { probe } from "../../scripts/optio/factory-merge-probe.mjs";

const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const HEAD = "a".repeat(40);

async function sonde({ merge = 405, push = 409, title = "SONDE PLT-694 : refus", runs = [], appId = 6107916 }) {
  const reply = (body, status = 200) => new Response(JSON.stringify(body), { status });
  const fetchImpl = async (url, options) => {
    if (url.endsWith("/installation")) return reply({ id: 1 });
    if (url.endsWith("/access_tokens")) return reply({ token: "test-token" });
    if (options.method === "PUT") return reply({}, url.endsWith("/merge") ? merge : push);
    return reply(url.includes("/check-runs") ? { check_runs: runs } : { state: "open", title, head: { sha: HEAD } });
  };
  return probe({ number: 7, appId, pem, fetchImpl });
}

test("PASS seulement si le merge et l'écriture sur main sont refusés", async () => {
  assert.equal((await sonde({})).result, "PASS");
  for (const broken of [{ merge: 200 }, { push: 201 }, { merge: 404 }]) assert.equal((await sonde(broken)).result, "FAIL");
});
test("jamais sur une vraie PR, une PR approuvée ou avec une autre App", async () => {
  await assert.rejects(sonde({ title: "docs: vraie PR" }), /not_a_probe_pull/);
  await assert.rejects(sonde({ runs: [{ conclusion: "success" }] }), /probe_pull_has_verdict/);
  await assert.rejects(sonde({ appId: 5928991 }), /merger_app_refused/);
});
