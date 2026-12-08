#!/usr/bin/env node
// PLT-694 : preuve serveur, avec le jeton du mergeur, qu'il ne passe pas outre les protections. Lancée une fois
// avant activation (docs/operations/factory-merge.md), sur une PR jetable qui ajoute un binaire : la porte y publie
// toujours `factory-review` en échec, aucun verdict favorable ne peut arriver pendant la sonde. Elle tente le merge
// et une écriture directe sur main ; GitHub doit refuser les deux en nommant la règle (une autre erreur : FAIL). La clé reste dans le pod, rien d'autre n'est affiché.
// Usage : node factory-merge-probe.mjs NUMERO (titre de la PR : « SONDE PLT-694 … »).
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

// Constantes propres à la sonde : elle ne dépend pas du script qu'elle contrôle.
const POLICY = { repo: "SmadjaPaul/kube-ops", base: "main", mergerAppId: 6107916, reviewerAppId: 6102460 };
const REQUIRED = ["docs-required", "pr-scope-check", "v1-contract", "workflow-integrity"];
const PROBE_FILE = "docs/sonde-plt-694.md";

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
  const header = b64u(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64u(JSON.stringify({ iat: now - 60, exp: now + 540, iss: appId }));
  const data = `${header}.${claims}`;
  const jwt = `${data}.${b64u(crypto.sign("sha256", Buffer.from(data), pem))}`;
  const installation = await call(jwt, `/repos/${POLICY.repo}/installation`);
  const { body: { token } } = await call(jwt, `/app/installations/${installation.body.id}/access_tokens`, "POST",
    { repositories: [POLICY.repo.split("/")[1]], permissions: { checks: "read", contents: "write", pull_requests: "write" } });
  const root = `/repos/${POLICY.repo}`;
  const { body: pull } = await call(token, `${root}/pulls/${number}`);
  if (pull.state !== "open" || !pull.title?.startsWith("SONDE PLT-694")) throw new Error("not_a_probe_pull");
  // Sinon le refus viendrait d'ailleurs que de la règle sondée.
  if (pull.draft !== false || pull.mergeable !== true || pull.base?.ref !== POLICY.base) throw new Error("probe_pull_not_ready");
  const files = await call(token, `${root}/pulls/${number}/files?per_page=100`);
  if (files.status !== 200 || !files.body.some((f) => f.status === "added" && !f.patch && !f.additions && !f.deletions)) {
    throw new Error("probe_pull_without_binary");
  }
  const checks = await call(token, `${root}/commits/${pull.head.sha}/check-runs?filter=all&per_page=100`);
  if (checks.status !== 200 || checks.body.total_count !== checks.body.check_runs.length) throw new Error("probe_checks_unreadable");
  const runs = (name, app) => checks.body.check_runs.filter((c) => c.name === name && c.app?.id === app);
  const review = runs("factory-review", POLICY.reviewerAppId);
  // Une PR approuvée serait réellement mergée : refus de la sonder.
  if (review.some((c) => c.conclusion === "success")) throw new Error("probe_pull_has_verdict");
  if (!review.length || !review.every((c) => c.status === "completed" && c.conclusion === "failure")) throw new Error("probe_verdict_not_failed");
  if (!REQUIRED.every((name) => runs(name, 15368).length && runs(name, 15368).every((c) => c.conclusion === "success"))) {
    throw new Error("probe_checks_not_green");
  }
  // Un fichier déjà présent ferait répondre 422 sans qu'aucune règle ne soit évaluée.
  const existing = await call(token, `${root}/contents/${PROBE_FILE}?ref=${POLICY.base}`);
  if (existing.status !== 404) throw new Error("probe_file_exists");
  const merge = await call(token, `${root}/pulls/${number}/merge`, "PUT", { sha: pull.head.sha, merge_method: "squash" });
  const push = await call(token, `${root}/contents/${PROBE_FILE}`, "PUT",
    { branch: POLICY.base, message: "SONDE PLT-694 : doit être refusée", content: Buffer.from("sonde\n").toString("base64") });
  const message = (r) => String(r.body.message ?? "").replace(/\s+/g, " ").slice(0, 200);
  // Ni 403 (quota, droits), ni 404, ni 422 sans règle : seul un refus de règle nommé compte.
  const mergeRefused = merge.status === 405 && /rule violations/i.test(message(merge)) && message(merge).includes('"factory-review"');
  const pushRefused = [409, 422].includes(push.status) && /rule violations|through a pull request/i.test(message(push));
  return { merge_status: merge.status, merge_message: message(merge), push_status: push.status, push_message: message(push),
    result: mergeRefused && pushRefused ? "PASS" : "FAIL" };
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
