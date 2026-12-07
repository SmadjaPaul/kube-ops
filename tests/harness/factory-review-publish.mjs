// PLT-768 : tests hors réseau du publieur `factory-review`. Lancé par factory-review-publish-test.sh.
import assert from "node:assert/strict";
import { test } from "node:test";
import { main } from "../../scripts/optio/factory-review-publish.mjs";

const HEAD = "a".repeat(40);
const OTHER = "b".repeat(40);
const APP = 4242;
const ARGS = ["--repo", "o/r", "--pr", "7", "--head", HEAD, "--reviewer-app-id", String(APP)];
const ENV = { FACTORY_REVIEW_PUBLISH: "enabled", GH_TOKEN: "test-token" };
const run = (extra = {}) => ({ name: "PR Agent - Review", head_sha: HEAD, status: "completed", conclusion: "success", app: { id: APP }, ...extra });

// Faux GitHub : `runs` = null simule une lecture des checks sans réponse.
function github({ runs = [run()], head = HEAD, publisher = APP, total, publishStatus = 201 } = {}) {
  const posts = [];
  const fetchImpl = async (url, options) => {
    const json = (body, status = 200) => new Response(JSON.stringify(body), { status });
    if (options.method === "POST") {
      posts.push(JSON.parse(options.body));
      return json({ app: { id: publisher } }, publishStatus);
    }
    if (url.endsWith("/pulls/7")) return json({ state: "open", head: { sha: head } });
    if (runs === null) throw new Error("timeout");
    return json({ total_count: total ?? runs.length, check_runs: runs });
  };
  return { fetchImpl, posts };
}

async function expect(options, conclusion, reason) {
  const { fetchImpl, posts } = github(options);
  const { code, out } = await main(ARGS, ENV, fetchImpl);
  assert.equal(out.reason, reason);
  assert.equal(code, conclusion === "success" ? 0 : 1);
  assert.deepEqual(posts.map((p) => [p.name, p.head_sha, p.conclusion]), [["factory-review", HEAD, conclusion]]);
}

test("PASS sur le SHA exact par l'App du relecteur : success", () => expect({}, "success", "pass"));

test("neutral (needs_review), skipped, failure : failure", async () => {
  for (const conclusion of ["neutral", "skipped", "failure", "cancelled", null]) {
    await expect({ runs: [run({ conclusion })] }, "failure", "verdict_not_pass");
  }
  await expect({ runs: [run(), run({ conclusion: "neutral" })] }, "failure", "verdict_not_pass");
});

test("push après la revue : failure", () => expect({ head: OTHER }, "failure", "head_moved"));

test("verdict d'un SHA différent : failure", () => expect({ runs: [run({ head_sha: OTHER })] }, "failure", "sha_mismatch"));

test("identité différente : failure", async () => {
  await expect({ runs: [run({ app: { id: 15368 } })] }, "failure", "wrong_identity");
  await expect({ runs: [run({ app: null })] }, "failure", "wrong_identity");
});

test("absence de réponse : failure", async () => {
  await expect({ runs: [] }, "failure", "no_verdict");
  await expect({ runs: [run({ status: "in_progress", conclusion: null })] }, "failure", "review_pending");
  await expect({ runs: null }, "failure", "checks_unreadable");
  await expect({ total: 101 }, "failure", "checks_unreadable");
});

test("jeton d'une autre App ou publication refusée : code 2", async () => {
  for (const [options, reason] of [[{ publisher: 1 }, "publisher_identity_mismatch"], [{ publishStatus: 403 }, "http_403"]]) {
    const { code, out } = await main(ARGS, ENV, github(options).fetchImpl);
    assert.deepEqual([code, out.reason], [2, reason]);
  }
});

test("désactivé par défaut et arguments refusés : aucun appel réseau", async () => {
  const never = () => assert.fail("network call");
  assert.deepEqual(await main(ARGS, { GH_TOKEN: "test-token" }, never), { code: 0, out: { published: false, reason: "disabled" } });
  const actions = ARGS.with(7, "15368");
  for (const [argv, env] of [[actions, ENV], [ARGS.with(5, "main"), ENV], [ARGS, { FACTORY_REVIEW_PUBLISH: "enabled" }]]) {
    assert.equal((await main(argv, env, never)).code, 2);
  }
});
