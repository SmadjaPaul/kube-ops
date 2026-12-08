// PLT-768, D-2026-12-08-02 : voie de revue locale, hors réseau. Clés jetables, créées ici et jamais écrites hors du temporaire.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { gate, passFailed } from "../../scripts/optio/factory-review-gate.mjs";
import { LOCAL_REVIEW_KEYS, verifies } from "../../scripts/optio/local-review.mjs";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "factory-review-local-test-"));
after(() => fs.rmSync(tmp, { recursive: true, force: true }));
const pem = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey.export({ type: "pkcs8", format: "pem" });
const pair = () => {
  const { privateKey, publicKey } = crypto.generateKeyPairSync("ed25519");
  return { privateKey, spki: publicKey.export({ type: "spki", format: "der" }).toString("base64") };
};
const mac = pair();
// Octets signés : même format que le signataire (local-review-sign.mjs), épinglé des deux côtés.
const soon = (seconds = 3600) => Math.floor(Date.now() / 1000) + seconds;
const attest = (key, repo, pr, head, { base = "main", mergeBase = BASE, exp = soon() } = {}) =>
  `v2.${exp}.${crypto.sign(null, Buffer.from(`local-review/v2\n${repo}\n${pr}\n${head}\n${base}\n${mergeBase}\n${exp}\n`), key).toString("base64url")}`;
const source = path.join(tmp, "source");
const git = (...args) => execFileSync("git", ["-C", source, "-c", "user.name=t", "-c", "user.email=t@t", ...args], { encoding: "utf8" }).trim();
const commit = (from, name, content) => {
  git("checkout", "-q", "--detach", from);
  fs.writeFileSync(path.join(source, name), content);
  git("add", name);
  git("commit", "-qm", name);
  return git("rev-parse", "HEAD");
};
execFileSync("git", ["init", "-q", "-b", "main", source]);
git("commit", "-qm", "base", "--allow-empty");
const BASE = git("rev-parse", "HEAD");
const HEAD = commit(BASE, "a.md", "x\n");
// La pointe de `main` est celle que la porte demande par son refspec.
const fetchFrom = (dir, _repo, refs) => {
  if (!fs.existsSync(dir)) execFileSync("git", ["init", "-q", "--bare", dir]);
  execFileSync("git", ["-C", dir, "fetch", "-q", "--no-tags", source, ...refs], { stdio: "ignore" });
};
const script = (name) => fs.readFileSync(new URL(`../../scripts/optio/${name}`, import.meta.url)).toString("base64");
const pull = { number: 7, state: "open", draft: false, title: "fix: x", body: "", changed_files: 1, user: { login: "SmadjaPaul", type: "User" },
  head: { sha: HEAD, ref: "claude/x", repo: { full_name: "o/r" } }, base: { sha: BASE, ref: "main", repo: { default_branch: "main", full_name: "o/r" } } };
const file = (filename, extra = {}) => ({ filename, additions: 1, deletions: 0, patch: "+x", ...extra });
const run = (name, conclusion = "success", extra = {}) => ({ id: 1, name, status: "completed", conclusion, app: { id: 15368 }, ...extra });
const good = attest(mac.privateKey, "o/r", 7, HEAD);
const status = (description = good, extra = {}) => ({ context: "local-review", state: "success", description, ...extra });

async function pass({ statuses = [status()], files = [file("docs/a.md")], runs = [run("v1-contract")], listed = {}, now = {}, existing = [],
  stale, keys = [mac.spki], git: fetched = fetchFrom, others = [] } = {}) {
  const writes = [];
  const calls = [];
  let reviews = 0;
  const reply = (body) => new Response(JSON.stringify(body));
  const fetchImpl = async (url, options) => {
    calls.push(url);
    if (url.endsWith("/installation")) return reply({ id: 1 });
    if (url.endsWith("/access_tokens")) return reply({ token: "test-token" });
    if (options.method !== "GET") {
      writes.push(JSON.parse(options.body));
      return reply({ id: 2 });
    }
    if (url.includes("/pulls?")) return reply([{ ...pull, ...listed }, ...others.map((other) => ({ ...pull, ...other }))]);
    if (url.includes("/files?")) return files ? reply(files) : new Response("{}", { status: 500 });
    if (url.includes("/statuses?")) return statuses ? reply(statuses) : new Response("{}", { status: 403 });
    const other = others.find((item) => url.endsWith(`/pulls/${item.number}`));
    if (other) return reply({ ...pull, ...other });
    if (url.endsWith(`/pulls/${listed.number ?? 7}`)) return reply({ ...pull, ...listed, ...now });
    if (url.endsWith("review-rechecks.json")) return reply({ content: Buffer.from("[]").toString("base64") });
    const scope = /contents\/scripts\/optio\/([a-z-]+\.(?:sh|mjs))$/.exec(url)?.[1];
    if (scope) return reply({ content: scope === stale ? "" : script(scope) });
    if (url.includes("/rules/branches/")) {
      return reply([{ type: "required_status_checks", parameters: { required_status_checks:
        ["v1-contract", "factory-review", "local-review"].map((context) => ({ context })) } }]);
    }
    if (url.includes("filter=latest")) return reply({ total_count: runs.length, check_runs: runs });
    if (url.includes("/check-suites?")) return reply({ check_suites: [] });
    if (url.includes("check_name=factory-review-attempt&")) return reply({ check_runs: [] });
    // Comme GitHub : un check écrit pendant le passage est relu, avec un id plus grand.
    return reply({ check_runs: [...existing, ...writes.filter((write) => write.name === "factory-review").map((write, index) => ({ ...write, id: 1000 + index }))] });
  };
  const review = () => { reviews += 1; return { out: { verdict: null, reason: "reviewer_failed" } }; };
  const done = await gate({ repo: "o/r", appId: 4242, pem, env: {}, tmp, fetchImpl, git: fetched, review, localKeys: keys });
  const verdicts = writes.filter((write) => write.name === "factory-review");
  return { done, reviews, verdicts, calls, writes, why: done.find((line) => line.reason === "local_review_refused")?.why };
}
const accepted = (result) => {
  assert.deepEqual([result.reviews, result.verdicts.map((check) => [check.conclusion, check.head_sha, check.external_id])],
    [0, [["success", HEAD, "local-review"]]]);
  assert.equal(result.verdicts[0].output.title, "factory-review: local_review_accepted");
};
const refused = (result) => assert.deepEqual(result.verdicts, []);

test("liste vide : voie fermée, aucune lecture de statut, revue ordinaire ; chaque clé épinglée est une SPKI Ed25519", async () => {
  for (const spki of LOCAL_REVIEW_KEYS) assert.equal(crypto.createPublicKey({ key: Buffer.from(spki, "base64"), format: "der", type: "spki" }).asymmetricKeyType, "ed25519");
  const result = await pass({ keys: [] });
  refused(result);
  assert.deepEqual([result.reviews, result.calls.some((url) => url.includes("/statuses?"))], [1, false]);
});
test("attestation valide : success sans modèle", async () => accepted(await pass()));
test("signature mauvaise, ancienne, d'une autre PR ou d'un autre dépôt, description malformée : revue ordinaire", async () => {
  for (const description of [attest(pair().privateKey, "o/r", 7, HEAD), attest(mac.privateKey, "o/r", 7, BASE), attest(mac.privateKey, "o/r", 8, HEAD),
    attest(mac.privateKey, "o/x", 7, HEAD), good.slice(3), `${good}A`, good.replace("v2.", "v1."), `v2.${soon()}.${"A".repeat(86)}`, "ok", "", null]) {
    const result = await pass({ statuses: [status(description)] });
    refused(result);
    assert.equal(result.reviews, 1, String(description));
  }
  for (const statuses of [[], [status(good, { context: "local-review-2" })]]) {
    refused(await pass({ statuses }));
  }
  const signed = { repo: "o/r", pr: 7, head: HEAD, base: "main", mergeBase: BASE };
  assert.deepEqual([verifies(good, [mac.spki], signed), verifies(good, ["pas-une-clé"], signed)], [true, false]);
  assert.ok(good.length <= 140);
});
test("base revue liée : autre branche de base, ou base de fusion déplacée depuis la signature : jamais admis", async () => {
  const other = await pass({ statuses: [status(attest(mac.privateKey, "o/r", 7, HEAD, { base: "autre" }))] });
  refused(other);
  assert.equal(other.why, "attestation_mismatch");
  // Signée quand le parent n'était pas sur `main` ; il y arrive ensuite : le diff n'est plus celui qui a été relu.
  const parent = commit(BASE, "p.md", "p\n");
  const head = commit(parent, "c.md", "c\n");
  const statuses = [status(attest(mac.privateKey, "o/r", 7, head))];
  const listed = (sha) => ({ head: { ...pull.head, sha: head }, base: { ...pull.base, sha } });
  assert.equal((await pass({ listed: listed(BASE), statuses })).done[0].reason, "local_review_accepted");
  git("update-ref", "refs/heads/main", parent);
  const moved = await pass({ listed: listed(parent), statuses });
  git("update-ref", "refs/heads/main", BASE);
  refused(moved);
  assert.equal(moved.why, "attestation_mismatch");
});
test("échéance signée : dépassée, à plus de 24 h ou réécrite : revue ordinaire", async () => {
  accepted(await pass({ statuses: [status(attest(mac.privateKey, "o/r", 7, HEAD, { exp: soon(86_400) }))] }));
  for (const description of [attest(mac.privateKey, "o/r", 7, HEAD, { exp: soon(-1) }), attest(mac.privateKey, "o/r", 7, HEAD, { exp: soon(86_460) }),
    attest(mac.privateKey, "o/r", 7, HEAD, { exp: soon(-60) }).replace(/\.\d+\./, `.${soon()}.`)]) {
    const result = await pass({ statuses: [status(description)] });
    refused(result);
    assert.equal(result.reviews, 1, description);
  }
});
test("plusieurs statuts : une signature valide suffit, un parasite plus récent ne la masque pas", async () => {
  accepted(await pass({ statuses: [status("junk"), status(good, { state: "pending" }), status()] }));
});
test("auteur App ou bot, branche de la factory, brouillon, mandat, tête déplacée : jamais admis", async () => {
  for (const [now, why] of [
    [{ user: { login: "homelab-optio-factory[bot]", type: "Bot" } }, "worker_lane"], [{ user: { login: "renovate[bot]", type: "User" } }, "worker_lane"],
    [{ user: { login: "x" } }, "worker_lane"], [{ head: { ...pull.head, ref: "optio/task-1" } }, "worker_lane"], [{ draft: true }, "draft"],
    [{ title: "MANDAT : x" }, "owner_mandate"], [{ body: "sous mandat" }, "owner_mandate"], [{ head: { ...pull.head, sha: BASE } }, "pull_changed"],
    [{ state: "closed" }, "pull_changed"], [{ base: { ...pull.base, ref: "autre" } }, "pull_changed"]]) {
    const result = await pass({ now });
    refused(result);
    assert.equal(result.why, why);
  }
  // Déjà brouillon dans la liste : ni voie locale ni modèle.
  const draft = await pass({ listed: { draft: true } });
  assert.deepEqual([draft.done.length, draft.writes.length], [0, 0]);
});
test("chemin réservé, renommage, RBAC par contenu, liste incomplète ou périmée : jamais admis", async () => {
  for (const [options, why] of [
    [{ files: [file(".github/workflows/x.yaml")] }, "scope_refused"], [{ files: [file("scripts/optio/local-review.mjs")] }, "scope_refused"],
    [{ files: [file("k8s/optional/factory-review/gate-cronjob.yaml")] }, "scope_refused"],
    [{ files: [file("docs/a.md", { previous_filename: "AGENTS.md" })] }, "scope_refused"],
    [{ files: [file("k8s/a/x.yaml", { patch: "+kind: ClusterRole" })] }, "scope_refused"],
    [{ now: { changed_files: 2 } }, "scope_refused"], [{ files: [] }, "scope_unreadable"], [{ now: { changed_files: undefined } }, "scope_unreadable"],
    // Clé retirée sur main alors que le pod exécute encore l'ancien GATE_COMMIT.
    [{ stale: "pr-gate.sh" }, "scope_list_stale"], [{ stale: "local-review.mjs" }, "scope_list_stale"]]) {
    const result = await pass(options);
    refused(result);
    assert.equal(result.why, why, JSON.stringify(options));
  }
  const unread = await pass({ files: null });
  refused(unread);
  assert.deepEqual([unread.done[0].reason, unread.reviews, passFailed(unread.done)], ["local_review_unreadable", 1, true]);
  const forbidden = await pass({ statuses: null });
  refused(forbidden);
  assert.deepEqual([forbidden.done[0].error, forbidden.reviews], ["http_403", 1]);
});
test("check requis ou facultatif rouge ou en cours, statut non vert : jamais admis ; ceux de la porte ne comptent pas", async () => {
  for (const [options, why] of [
    [{ runs: [run("v1-contract", "failure")] }, "checks_failed"], [{ runs: [run("v1-contract", null, { status: "in_progress" })] }, "checks_pending"],
    [{ runs: [] }, "checks_missing"], [{ runs: [run("v1-contract"), run("gitleaks", "failure")] }, "checks_not_green"],
    [{ runs: [run("v1-contract"), run("semgrep", null, { status: "queued" })] }, "checks_not_green"],
    // Deux workflows au job de même nom : le succès de l'un ne masque pas l'échec de l'autre.
    [{ runs: [run("v1-contract"), run("gitleaks", "failure"), run("gitleaks", "success", { id: 2 })] }, "checks_not_green"],
    [{ statuses: [status(), { context: "autre", state: "failure" }] }, "checks_not_green"]]) {
    const result = await pass(options);
    refused(result);
    assert.equal(result.why, why);
  }
  accepted(await pass({ runs: [run("v1-contract", "failure"), run("v1-contract", "success", { id: 2 }), run("factory-review", "failure"), run("factory-review-attempt", "neutral")],
  statuses: [status(), { context: "autre", state: "success" }, { context: "autre", state: "failure" }] }));
});
test("refus du modèle sur la même tête : l'attestation le dépasse par un nouveau check, un succès n'est jamais relu", async () => {
  const refusal = { status: "completed", conclusion: "failure", external_id: "" };
  for (const existing of [[refusal], [refusal, refusal, refusal]]) {
    const result = await pass({ existing });
    accepted(result);
    // Historique gardé : aucune mise à jour d'un ancien check.
    assert.equal(result.writes.length, 1);
  }
  const bad = await pass({ existing: [refusal], statuses: [status("junk")] });
  assert.deepEqual([bad.reviews, bad.writes.length], [0, 0]);
  assert.equal((await pass({ existing: [{ status: "completed", conclusion: "success" }] })).writes.length, 0);
});
test("binaire, plusieurs bases ou base périmée : jamais admis ; git en panne : passage en erreur, jamais accepté", async () => {
  const left = commit(BASE, "l.md", "l\n");
  const right = commit(BASE, "r.md", "r\n");
  const merged = git("commit-tree", `${left}^{tree}`, "-p", left, "-p", right, "-m", "main");
  const crafted = git("commit-tree", `${right}^{tree}`, "-p", left, "-p", right, "-m", "pr");
  const newer = commit(BASE, "guard.sh", "exit 1\n");
  for (const [head, tip, why] of [[commit(BASE, "blob.bin", Buffer.from([0, 1, 2])), BASE, "binary_change"],
    [crafted, merged, "ambiguous_merge_base"], [commit(newer, "n.md", "n\n"), newer, "stale_merge_base"]]) {
    git("update-ref", "refs/heads/main", tip);
    const now = { head: { ...pull.head, sha: head } };
    const result = await pass({ listed: now, statuses: [status(attest(mac.privateKey, "o/r", 7, head))] });
    git("update-ref", "refs/heads/main", BASE);
    refused(result);
    assert.equal(result.why, why);
  }
  const broken = await pass({ git: () => { throw new Error("fetch"); } });
  refused(broken);
  assert.deepEqual([broken.done[0].error, passFailed(broken.done), passFailed((await pass()).done)], ["fetch", true, false]);
});

// Succès local déjà publié sur la tête, puis historique rejoué d'un passage au suivant.
const published = { id: 10, status: "completed", conclusion: "success", external_id: "local-review" };
const refusedByModel = { id: 5, status: "completed", conclusion: "failure", external_id: "" };
const then = (history, result) => [...history, ...result.verdicts.map((check, index) => ({ ...check, id: 100 + history.length + index }))];
const expired = () => [status(attest(mac.privateKey, "o/r", 7, HEAD, { exp: soon(-1) }))];
const revoked = (result, why, title = "local_review_stale", reviews = 0) => {
  assert.deepEqual(result.verdicts.map((check) => [check.conclusion, check.head_sha, check.output.title]), [["failure", HEAD, `factory-review: ${title}`]]);
  assert.equal(result.reviews, reviews);
  if (why) assert.equal(result.done.find((line) => line.conclusion === "failure").why, why);
};
const untouched = (result) => assert.deepEqual([result.writes.length, result.reviews, passFailed(result.done)], [0, 0, false]);
const unreadable = (result, reason = "local_review_unreadable") =>
  assert.deepEqual([result.writes.length, result.reviews, result.done.map((line) => line.reason), passFailed(result.done)], [0, 0, [reason], true]);
const moveMain = async (tip, work) => {
  git("update-ref", "refs/heads/main", tip);
  try {
    return await work();
  } finally {
    git("update-ref", "refs/heads/main", BASE);
  }
};

test("succès local revérifié : conservé tant que l'attestation vaut, révoqué à l'échéance, sans statut ou clé retirée", async () => {
  untouched(await pass({ existing: [published] }));
  for (const [options, why] of [[{ statuses: expired() }, "no_attestation"], [{ statuses: [] }, "no_attestation"], [{ keys: [] }, "no_attestation"],
    [{ stale: "local-review.mjs" }, "scope_list_stale"], [{ stale: "pr-gate.sh" }, "scope_list_stale"],
    [{ now: { title: "MANDAT : x" } }, "owner_mandate"], [{ now: { head: { ...pull.head, ref: "optio/x" } } }, "worker_lane"],
    [{ files: [file("AGENTS.md")] }, "scope_refused"], [{ statuses: [status(attest(mac.privateKey, "o/r", 7, HEAD, { base: "autre" }))] }, "attestation_mismatch"]]) {
    revoked(await pass({ existing: [published], ...options }), why);
  }
});
test("autre PR sur la même tête : révoqué une fois, jamais republié tant qu'elle reste ; brouillon ignoré", async () => {
  const others = [{ number: 8 }];
  const first = await pass({ existing: [published], others });
  // L'autre PR, jamais relue, passe à la revue du modèle.
  revoked(first, "attestation_mismatch", undefined, 1);
  // Pas de bascule succès/échec : la PR signée ne republie pas, quel que soit le passage.
  const next = await pass({ existing: then([published], first), others });
  assert.deepEqual([next.verdicts, next.why], [[], "head_shared"]);
  // La PR signée fermée, il ne reste que l'autre.
  revoked(await pass({ existing: [published], listed: { number: 8 } }), "attestation_mismatch");
  untouched(await pass({ existing: [published], others: [{ number: 8, draft: true }] }));
});
test("base de fusion différente de celle signée : succès révoqué", async () => {
  const parent = commit(BASE, "p.md", "p\n");
  const head = commit(parent, "c.md", "c\n");
  const options = { statuses: [status(attest(mac.privateKey, "o/r", 7, head))], listed: { head: { ...pull.head, sha: head } },
    now: { head: { ...pull.head, sha: head } }, existing: [published] };
  untouched(await pass(options));
  const base = { ...pull.base, sha: parent };
  const result = await moveMain(parent, () => pass({ ...options, listed: { ...options.listed, base }, now: { ...options.now, base } }));
  assert.deepEqual(result.verdicts.map((check) => [check.conclusion, check.head_sha]), [["failure", head]]);
  assert.equal(result.done[0].why, "attestation_mismatch");
});
test("panne de lecture : rien n'est publié, le passage est en erreur", async () => {
  unreadable(await pass({ existing: [published], statuses: null }));
  unreadable(await pass({ existing: [published], files: null }));
  unreadable(await pass({ existing: [published], files: [] }));
  const broken = () => { throw new Error("fetch"); };
  const down = await pass({ existing: [published], git: broken });
  assert.deepEqual([down.writes.length, down.done.map((line) => line.reason), passFailed(down.done)],
    [0, ["local_review_unreadable", "overlap_unreadable"], true]);
  unreadable(await pass({ existing: [{ ...published, external_id: "r1" }], git: broken }), "overlap_unreadable");
});
test("git en panne : l'attestation échue est révoquée quand même", async () => {
  revoked(await pass({ existing: [published], statuses: expired(), git: () => { throw new Error("fetch"); } }), "no_attestation");
});
test("fork sur la même tête : ni révocation, ni blocage de la voie, ni écriture pour lui", async () => {
  for (const repo of [{ full_name: "x/r" }, null]) {
    const others = [{ number: 8, head: { ...pull.head, repo } }];
    untouched(await pass({ existing: [published], others }));
    accepted(await pass({ others }));
  }
});
test("coût borné : une revalidation par tête, arrêt à la première PR sœur non couverte", async () => {
  const others = [{ number: 8 }, { number: 9 }];
  const reads = (result, number) => result.calls.filter((url) => url.includes(`/pulls/${number}/files?`)).length;
  const covered = [7, 8, 9].map((number) => status(attest(mac.privateKey, "o/r", number, HEAD)));
  const kept = await pass({ existing: [published], others, statuses: covered });
  untouched(kept);
  assert.deepEqual([7, 8, 9].map((number) => reads(kept, number)), [1, 1, 1]);
  // La 9 n'est lue que pour elle-même : la 7 s'arrête à la 8.
  assert.equal(reads(await pass({ others }), 9), 1);
});
test("CI en cours ou absente : ni révocation, ni refus durable masqué ; terminée en échec : révocation", async () => {
  const queued = run("semgrep", null, { status: "queued" });
  for (const options of [{ runs: [run("v1-contract", null, { status: "in_progress" })] }, { runs: [] }, { runs: [run("v1-contract"), queued] },
    { statuses: [status(), { context: "autre", state: "pending" }] }]) {
    untouched(await pass({ existing: [published], ...options }));
    revoked(await pass({ existing: [published], ...options, statuses: expired() }), "no_attestation");
    revoked(await pass({ existing: [published], runs: options.runs, statuses: [status(attest(mac.privateKey, "o/r", 8, HEAD))] }), "attestation_mismatch");
  }
  for (const [options, why] of [[{ runs: [run("v1-contract", "failure")] }, "checks_failed"],
    [{ runs: [run("v1-contract"), run("gitleaks", "failure"), queued] }, "checks_not_green"],
    [{ runs: [run("v1-contract"), run("osv-scanner", "cancelled")] }, "checks_not_green"],
    [{ statuses: [status(), { context: "autre", state: "failure" }] }, "checks_not_green"]]) {
    revoked(await pass({ existing: [published], ...options }), why);
  }
  untouched(await pass({ existing: [published], runs: [run("v1-contract"), run("factory-review", "failure")] }));
});
test("après révocation : re-signature admise, modèle possible, refus antérieur du modèle toujours bloquant", async () => {
  const history = then([published], await pass({ existing: [published], statuses: expired() }));
  accepted(await pass({ existing: history }));
  const again = await pass({ existing: history, statuses: expired() });
  assert.deepEqual([again.verdicts, again.reviews], [[], 1]);
  // Les checks de la voie locale ne comptent pas dans les trois verdicts du modèle.
  const many = [history, history].flat().map((check, index) => ({ ...check, id: 200 + index, conclusion: "failure" }));
  assert.equal((await pass({ existing: many, statuses: expired() })).reviews, 1);
  const blocked = [refusedByModel, published];
  const first = await pass({ existing: blocked, statuses: expired() });
  revoked(first, "no_attestation");
  untouched(await pass({ existing: then(blocked, first), statuses: expired() }));
});
test("un succès du modèle n'est pas revérifié ; une course avec la liste des PR ne révoque pas", async () => {
  untouched(await pass({ existing: [{ ...published, external_id: "r1" }], statuses: expired() }));
  for (const now of [{ head: { ...pull.head, sha: BASE } }, { state: "closed" }, { draft: true }]) untouched(await pass({ existing: [published], now }));
});
test("recouvrement : succès local ou du modèle remplacé, ni revue ni acceptation ensuite ; sans recouvrement rien ne change", async () => {
  const model = { id: 10, status: "completed", conclusion: "success", external_id: "r1" };
  await moveMain(commit(BASE, "other.md", "o\n"), async () => {
    for (const check of [published, model]) untouched(await pass({ existing: [check] }));
    accepted(await pass());
  });
  await moveMain(commit(BASE, "a.md", "main\n"), async () => {
    for (const check of [published, model]) {
      const result = await pass({ existing: [check] });
      revoked(result, null, "base_overlap");
      assert.equal(result.verdicts[0].external_id, "base-overlap");
      const next = await pass({ existing: then([check], result) });
      assert.deepEqual([next.writes.length, next.reviews], [0, 0]);
    }
    for (const existing of [[], [refusedByModel]]) {
      const result = await pass({ existing });
      assert.deepEqual([result.writes.length, result.reviews, result.done.map((line) => line.reason)], [0, 0, ["base_overlap"]]);
    }
    // PR mergée ou fermée depuis la liste : jamais touchée. PR déjà fermée : hors de la liste des PR ouvertes.
    untouched(await pass({ existing: [model], now: { state: "closed", merged: true } }));
  });
});
