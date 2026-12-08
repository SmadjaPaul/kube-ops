#!/usr/bin/env node
// PLT-694 : preuve serveur, avec le jeton du mergeur, qu'il ne passe pas outre les protections. Lancée une fois
// avant activation (docs/operations/factory-merge.md), sur une PR jetable SANS verdict. Elle tente le merge et une
// écriture directe sur main ; GitHub doit refuser les deux. La clé reste dans le pod, rien d'autre n'est affiché.
// Usage : node factory-merge-probe.mjs NUMERO (titre de la PR : « SONDE PLT-694 … »).
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

// Constantes propres à la sonde : elle ne dépend pas du script qu'elle contrôle.
const POLICY = { repo: "SmadjaPaul/kube-ops", base: "main", mergerAppId: 6107916 };

export async function probe({ number, appId, pem, fetchImpl = fetch }) {
  if (appId !== POLICY.mergerAppId) throw new Error("merger_app_refused");
  const call = async (token, url, method = "GET", body) => {
    const response = await fetchImpl(`https://api.github.com${url}`, {
      method, body: body && JSON.stringify(body), redirect: "error", signal: AbortSignal.timeout(30_000),
      headers: { authorization: `Bearer ${token}`, accept: "application/vnd.github+json", "x-github-api-version": "2022-11-28" },
    });
    return { status: response.status, body: await response.json().catch(() => ({})) };
  };
  const now = Math.floor(Date.now() / 1000);
  const b64u = (value) => Buffer.from(value).toString("base64url");
  const data = `${b64u('{"alg":"RS256","typ":"JWT"}')}.${b64u(JSON.stringify({ iat: now - 60, exp: now + 540, iss: appId }))}`;
  const jwt = `${data}.${b64u(crypto.sign("sha256", Buffer.from(data), pem))}`;
  const installation = await call(jwt, `/repos/${POLICY.repo}/installation`);
  const { body: { token } } = await call(jwt, `/app/installations/${installation.body.id}/access_tokens`, "POST",
    { repositories: [POLICY.repo.split("/")[1]], permissions: { checks: "read", contents: "write", pull_requests: "write" } });
  const root = `/repos/${POLICY.repo}`;
  const { body: pull } = await call(token, `${root}/pulls/${number}`);
  if (pull.state !== "open" || !pull.title?.startsWith("SONDE PLT-694")) throw new Error("not_a_probe_pull");
  const checks = await call(token, `${root}/commits/${pull.head.sha}/check-runs?check_name=factory-review&filter=all`);
  // Une PR approuvée serait réellement mergée : refus de la sonder.
  if (checks.status !== 200 || checks.body.check_runs.some((c) => c.conclusion === "success")) throw new Error("probe_pull_has_verdict");
  const merge = await call(token, `${root}/pulls/${number}/merge`, "PUT", { sha: pull.head.sha, merge_method: "squash" });
  const push = await call(token, `${root}/contents/docs/sonde-plt-694.md`, "PUT",
    { branch: POLICY.base, message: "SONDE PLT-694 : doit être refusée", content: Buffer.from("sonde\n").toString("base64") });
  const refused = (status) => [403, 405, 409, 422].includes(status);
  return { merge_status: merge.status, push_status: push.status, result: refused(merge.status) && refused(push.status) ? "PASS" : "FAIL" };
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const dir = process.env.FACTORY_MERGE_APP_DIR || "/var/run/secrets/factory-merge/github-app";
    const read = (name) => fs.readFileSync(path.join(dir, name), "utf8").trim();
    const out = await probe({ number: Number(process.argv[2]), appId: Number(read("app-id")), pem: read("private-key.pem") });
    console.log(JSON.stringify(out));
    process.exitCode = out.result === "PASS" ? 0 : 1;
  } catch (error) {
    console.error(JSON.stringify({ error: /^[a-z0-9_]+$/.test(error.message) ? error.message : "probe_failed" }));
    process.exitCode = 2;
  }
}
