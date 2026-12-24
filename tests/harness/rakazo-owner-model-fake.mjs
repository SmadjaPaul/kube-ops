// PLT-1057: runs owner-model.mjs against a local fake of the Rakazo API (ephemeral port, no real secret).
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";

const script = process.argv[2];
const password = "fake-owner-password-7Qx";
const apiKey = "fake-gateway-key-9Zr";
const session = "fake-session-value-3Lm";
const origin = "https://ai.example.test";
const baseUrl = "http://gateway.example.test:4000/v1";
const work = mkdtempSync(join(tmpdir(), "rakazo-owner-model."));
writeFileSync(join(work, "password"), password);
writeFileSync(join(work, "api-key"), apiKey);

const signIn = { email: "owner@example.test", password, rememberMe: false };

const connection = { id: "cred-1", provider: "openai-compatible", label: "x", baseUrl, modelId: "personal/rakazo" };

// scenario: credentials listed, roles already chosen, path that answers an error.
async function run({ credentials = [], primaries = {}, failing, status = 500 } = {}) {
  const calls = [];
  const server = createServer((request, response) => {
    let body = "";
    request.on("data", (chunk) => (body += chunk));
    request.on("end", () => {
      const path = request.url;
      const input = body ? JSON.parse(body) : undefined;
      calls.push({ path, input, headers: request.headers });
      const reply = (code, value, headers = {}) => {
        response.writeHead(code, { "content-type": "application/json", ...headers });
        response.end(JSON.stringify(value));
      };
      // An error body that echoes the request: none of it may reach the log.
      if (path === failing) return reply(status, { json: { message: `${body} ${session}` } });
      if (path === "/health") return reply(200, {});
      if (path === "/api/auth/sign-in/email") {
        // Like the application: only the exact address and password open a session.
        if (!isDeepStrictEqual(input, signIn)) return reply(401, {});
        return reply(200, { token: session }, { "set-cookie": `__Secure-s=${session}; Path=/; HttpOnly; Secure` });
      }
      if (path === "/api/auth/sign-out") return reply(200, {});
      if (path === "/rpc/models/credentials") return reply(200, { json: credentials });
      if (path === "/rpc/models/connect") return reply(200, { json: connection });
      if (path === "/rpc/models/role") return reply(200, { json: { primary: primaries[input.json.role] ?? null } });
      if (path === "/rpc/models/setRole") return reply(200, { json: { primary: input.json.primary } });
      return reply(404, {});
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const child = spawn(process.execPath, [script], {
    env: {
      RAKAZO_API_URL: `http://127.0.0.1:${server.address().port}`,
      WEB_ORIGIN: origin,
      OWNER_EMAIL: signIn.email,
      MODEL_BASE_URL: baseUrl,
      MODEL_ID: "personal/rakazo",
      OWNER_PASSWORD_FILE: join(work, "password"),
      MODEL_API_KEY_FILE: join(work, "api-key"),
      API_WAIT_MS: "0",
      REQUEST_TIMEOUT_MS: "5000",
    },
  });
  let output = "";
  child.stdout.on("data", (chunk) => (output += chunk));
  child.stderr.on("data", (chunk) => (output += chunk));
  const code = await new Promise((resolve) => child.on("close", resolve));
  server.close();
  server.closeAllConnections();
  assert.equal(code, 0, output);
  for (const value of [password, apiKey, session]) assert.ok(!output.includes(value), "a secret value was printed");
  const paths = calls.map((call) => call.path);
  const inputs = (path) => calls.filter((call) => call.path === path).map((call) => call.input.json);
  assert.ok(paths.filter((path) => path === "/api/auth/sign-in/email").length <= 1, "more than one sign-in");
  return { output: output.trim(), calls, paths, inputs };
}

const primary = { provider: "openai-compatible", modelId: "personal/rakazo", credentialId: "cred-1" };
try {
  // Creation, with an unrelated compatible connection that must stay untouched.
  let result = await run({ credentials: [{ ...connection, id: "other", modelId: "other-model" }] });
  assert.equal(result.output, "RAKAZO_MODELE_PROPRIETAIRE=CREE");
  assert.deepEqual(
    result.calls.filter((call) => call.path === "/api/auth/sign-in/email").map((call) => call.input),
    [signIn],
  );
  assert.deepEqual(result.inputs("/rpc/models/connect"), [
    {
      provider: "openai-compatible",
      baseUrl,
      apiKey,
      modelId: "personal/rakazo",
      label: "Claude (passerelle)",
      contextWindow: 64000,
      maxTokens: 8192,
      credentialId: null,
      makeDefault: true,
      scope: "account",
    },
  ]);
  assert.deepEqual(result.inputs("/rpc/models/setRole"), [{ role: "approval", primary, scope: "account" }]);
  for (const call of result.calls.filter((call) => call.path.startsWith("/rpc/"))) {
    assert.equal(call.headers.origin, origin);
    assert.equal(call.headers.cookie, `__Secure-s=${session}`);
  }
  assert.equal(result.paths.at(-1), "/api/auth/sign-out");

  // Already present with both roles chosen: nothing is written.
  result = await run({ credentials: [connection], primaries: { main: primary, approval: primary } });
  assert.equal(result.output, "RAKAZO_MODELE_PROPRIETAIRE=DEJA_PRESENT");
  assert.ok(!result.paths.includes("/rpc/models/connect") && !result.paths.includes("/rpc/models/setRole"));

  // Present after an interrupted run: only the empty role is completed.
  result = await run({ credentials: [connection], primaries: { main: primary } });
  assert.equal(result.output, "RAKAZO_MODELE_PROPRIETAIRE=DEJA_PRESENT");
  assert.ok(!result.paths.includes("/rpc/models/connect"));
  assert.deepEqual(result.inputs("/rpc/models/setRole"), [{ role: "approval", primary, scope: "account" }]);

  // A wrong password opens no session and writes nothing.
  writeFileSync(join(work, "password"), "wrong-password");
  result = await run();
  assert.equal(result.output, "error RAKAZO_MODELE_PROPRIETAIRE=ECHEC connexion");
  assert.ok(!result.paths.some((path) => path.startsWith("/rpc/")));
  writeFileSync(join(work, "password"), password);

  // Failures: one named step, no retry, exit 0.
  for (const [failing, step] of [
    ["/health", "attente-api"],
    ["/api/auth/sign-in/email", "connexion"],
    ["/rpc/models/credentials", "lecture"],
    ["/rpc/models/connect", "creation"],
    ["/rpc/models/setRole", "role-approbation"],
  ]) {
    result = await run({ failing, status: failing.includes("sign-in") ? 429 : 500 });
    assert.equal(result.output, `error RAKAZO_MODELE_PROPRIETAIRE=ECHEC ${step}`);
    if (failing !== "/health") assert.equal(result.paths.filter((path) => path === failing).length, 1);
    if (step === "connexion") assert.ok(!result.paths.some((path) => path.startsWith("/rpc/")));
  }
} finally {
  rmSync(work, { recursive: true, force: true });
}
