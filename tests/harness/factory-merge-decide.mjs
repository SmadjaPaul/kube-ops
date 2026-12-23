// PLT-694 : preuves négatives de la décision du mergeur, hors réseau (instantanés construits à la main).
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { allowedPath, evaluate as judge, POLICY, REGISTRY } from "../../scripts/optio/factory-merge-decide.mjs";
import { mergeTree } from "../../scripts/optio/factory-merge-git.mjs";
import { publish } from "../../scripts/optio/factory-review-publish.mjs";

const HEAD = "a".repeat(40);
const MAIN = "c".repeat(40);
const REPO = POLICY.repo;
const NOW = Date.parse("2026-12-23T00:00:00Z"); // horloge fixe, avant la fin d'admission de SmadjaPaul : ces tests ne dépendent pas de la date du jour
const evaluate = (w, policy = POLICY, now = NOW) => judge(w, policy, now);
const check = (name, app, extra = {}) => ({ id: 10, name, head_sha: HEAD, app: { id: app }, check_suite: { id: app }, status: "completed",
  conclusion: "success", output: { title: `${name}: pass` }, ...extra });

const [WORKER, AGENT] = POLICY.workers; // admis sur kube-ops : worker Optio (optio/) et agents, compte SmadjaPaul (claude/)
// Un monde mergeable ; chaque cas en casse une seule chose.
function world(author = WORKER) {
  const required = Object.entries(POLICY.checks).map(([context, id]) => ({ context, integration_id: id }));
  const files = [{ filename: "docs/architecture/note.md", removed: false, mode: "100644", binary: false, additions: 2, deletions: 1 }];
  return {
    pull: { number: 7, state: "open", merged: false, draft: false, title: "docs: note", body: null,
      mergeable: true, mergeable_state: "blocked", user: { login: author.login, id: author.id, type: author === WORKER ? "Bot" : "User" }, head: { sha: HEAD, ref: `${author.prefix}task-1`, repo: { full_name: REPO } },
      base: { ref: "main", repo: { full_name: REPO } } },
    main: MAIN,
    compare: { status: "diverged", behind_by: 3, total_commits: 1, commits: [{ sha: HEAD, parents: [{ sha: MAIN }] }] },
    merge: { files, overlap: false }, // résultat réel du merge (git merge-tree), seule liste de fichiers jugée
    reviews: [], events: [], comments: [], others: [],
    checks: required.map((c) => check(c.context, c.integration_id)),
    rules: [{ type: "update", ruleset_id: 3 }, { type: "pull_request", ruleset_id: 1 }, { type: "non_fast_forward", ruleset_id: 2 },
      { type: "required_status_checks", ruleset_id: 1, parameters: { required_status_checks: required } }],
    rulesets: { 1: { current_user_can_bypass: "never" }, 2: { current_user_can_bypass: "never" }, 3: { current_user_can_bypass: "pull_requests_only" } },
  };
}

const review = (id, state, login = "someone") => ({ id, state, user: { login } });
const dismissed = (id, state, type) => ({ event: "review_dismissed", actor: type && { type }, dismissed_review: { review_id: id, state } });
const comment = (body, type = "User") => ({ event: "commented", body, user: { login: "x", type } });
const file = (w, filename, extra = {}) => { w.merge.files[0] = { ...w.merge.files[0], filename, ...extra }; };
const verdict = (w) => w.checks.find((c) => c.name === "factory-review");
const required = (w, name) => w.checks.find((c) => c.name === name);

test("positif : auteurs admis de kube-ops, chacun sur sa branche", () => {
  assert.deepEqual(POLICY.workers, [{ login: "homelab-optio-factory[bot]", id: 361336813, prefix: "optio/" }, { login: "SmadjaPaul", id: 42036416, prefix: "claude/", until: "2027-01-31T22:59:00Z" }]);
  for (const author of POLICY.workers) {
    const w = world(author);
    assert.deepEqual(evaluate(w), []);
    file(w, "k8s/applications/x/deployment.yaml", { patch: " kind: Deployment\n+a: 1" });
    assert.deepEqual(evaluate(w), []);
  }
});
test("positif : mergeable, et une relance verte dans la même suite remplace un échec", () => {
  assert.deepEqual(evaluate(world()), []);
  const w = world();
  required(w, "docs-required").conclusion = "failure";
  w.checks.push(check("docs-required", 15368, { id: 11 }));
  assert.deepEqual(evaluate(w), []);
});

test("retard sur main avec recouvrement : accepté tant que le merge est sans conflit ; un conflit refuse", () => {
  const w = world();
  w.merge.overlap = true;
  assert.deepEqual(evaluate(w), []);
  delete w.merge.overlap;
  assert.deepEqual(evaluate(w), []);
  w.merge = null;
  assert.ok(evaluate(w).includes("merge_conflict"));
});
test("recommandation ne réserve rien ; un run annulé puis rejoué vert ne juge rien", () => {
  const w = world();
  w.pull.body = "Recommandation validée.";
  w.checks.push(check("pr-scope-check", 15368, { id: 9, check_suite: { id: 98 }, conclusion: "cancelled" }));
  assert.deepEqual(evaluate(w), []);
});

test("retenue : les comptes rendus des bots et le vocabulaire courant ne retiennent rien", () => {
  for (const author of POLICY.workers) {
    const w = world(author);
    w.pull.title = "docs: fusionner deux notes";
    w.pull.body = "Recommandation : ne pas mergerait rien. Merge déterministe ; ne pas toucher au merge.";
    w.events = [comment("| Chemin réservé / MANDAT | PASS | aucun MANDAT dans le titre |", "Bot"), comment("Mandatory review done.", "Bot"),
      comment("Aucun MANDAT requis. Fusion sans **mandat** requis.", "Bot"), comment("La description doit porter la ligne « Merge réservé à Paul : raison »."),
      comment("Le merge réservé à Paul reste rare.", "Bot"),
      comment("Fusion des deux listes réservées.\nMerge réservé à Pauline ou à une équipe.\nLa procédure dit quand la fusion est réservée à Paul.", "Bot"),
      comment("Relu : prêt à merger. Recommandation suivie."), { event: "labeled" }, { ...comment(null), event: "reviewed" }, { event: "review_dismissed", body: "MANDAT" }];
    assert.deepEqual(evaluate(w), []);
  }
});

test("retenue : « aucun MANDAT » seul sur sa ligne dans la description d'un bot ne retient pas ; tout autre MANDAT retient", () => {
  const held = (author, body, title = "docs: note") => {
    const w = world(author);
    return evaluate({ ...w, pull: { ...w.pull, body, title } }).includes("owner_reserved");
  };
  for (const body of ["Aucun MANDAT.", "- aucun **MANDAT**\r\n- fin", "Fait.\n\n> Aucun MANDAT requis.\nFin.", "Aucun MANDAT requis", "| aucun MANDAT | PASS |", "aucun MANDAT"]) {
    assert.deepEqual([held(WORKER, body), held(AGENT, body)], [false, true], body);
    assert.equal(held(WORKER, `${body}\n\nMANDAT requis`), true, body);
    assert.equal(held(WORKER, null, `docs: ${body}`), true, body);
  }
  for (const body of ["Aucun MANDAT accordé.", "Aucun MANDAT\nn'a été donné.", "aucun MANDAT, attendre", "Livrer seulement avec MANDAT.", "Rien sans MANDAT.", "aucun mandataire", "Aucun MANDAT. Ne pas merger.", "Risque : aucun MANDAT requis, docs seules", "## Blockers\nAucun\n\nMANDAT requis : objet RBAC, attendre Paul", "Blockers : aucun\nMANDAT requis", "Risque : aucun\r\n\r\nMANDAT requis", "Aucun\n\n## MANDAT requis", "Blocage : aucun\n\n**MANDAT**\n\nsuite", "Aucun MANDAT requis n'a été obtenu", "Aucun MANDAT requis sauf pour le RBAC", "Aucun MANDAT requis\nsauf x", "Aucun MANDAT requis... sauf x", "Aucun MANDAT requis ; sauf x", "Aucun MANDAT. MANDAT requis", "Aucun MANDAT requis. MANDAT"]) assert.equal(held(WORKER, body), true, body);
});
test("retenue : temps borné sur un long texte", () => {
  const w = world();
  w.events = [comment(`${"\n".repeat(65_000)}x`, "Bot"), comment(`${"ne ".repeat(20_000)}x`, "Bot"), comment(" ".repeat(60_000), "Bot")];
  const start = performance.now();
  assert.deepEqual(evaluate(w), []);
  assert.ok(performance.now() - start < 1500);
});

test("une annulation postérieure au vert, ou sans remplaçant vert, refuse toujours", () => {
  for (const extra of [{ id: 11, conclusion: "cancelled" }, { id: 9, conclusion: "failure" }]) {
    const w = world();
    w.checks.push(check("pr-scope-check", 15368, { check_suite: { id: 98 }, ...extra }));
    assert.ok(evaluate(w).includes("check_not_green:pr-scope-check"));
  }
});

test("une autre PR sur la même tête : une annulation n'est plus filtrée", () => {
  const w = world();
  w.others = [{ reviews: [], events: [] }];
  w.checks.push(check("pr-scope-check", 15368, { id: 9, check_suite: { id: 98 }, conclusion: "cancelled" }));
  assert.ok(evaluate(w).includes("check_not_green:pr-scope-check"));
});

const refused = {
  // Un commit de merge fabriqué donne plusieurs bases : le diff d'une seule base cache ce qui sera annulé.
  merge_commit_in_branch: [(w) => { w.compare.commits[0].parents.push({ sha: "d".repeat(40) }); }, (w) => { delete w.compare.commits[0].parents; }],
  commits_unreadable: [(w) => { w.compare.total_commits = 2; }, (w) => { w.compare.commits = []; w.compare.total_commits = 0; }],
  merge_conflict: [(w) => { w.merge = null; }],
  base_changed: [(w) => { w.events = [{ event: "base_ref_changed" }]; }, (w) => { w.events = [{ event: "automatic_base_change_succeeded" }]; }],
  changes_requested_elsewhere: [(w) => { w.others = [{ reviews: [review(1, "CHANGES_REQUESTED")], events: [] }]; }],
  not_factory_author: [(w) => { w.pull.user.id = 1; }, (w) => { w.pull.user.login = "someone"; }, (w) => { w.pull.user = null; }],
  not_factory_branch: [(w) => { w.pull.head.ref = "renovate/x"; }, (w) => { w.pull.head.ref = "claude-x"; }, (w) => { w.pull.head.ref = "x/claude/optio/y"; },
    // Branche au préfixe de l'autre auteur.
    (w) => { w.pull.head.ref = `${w.pull.user.login === AGENT.login ? WORKER.prefix : AGENT.prefix}x`; }],
  not_open: [(w) => { w.pull.state = "closed"; }],
  draft: [(w) => { w.pull.draft = true; }, (w) => { delete w.pull.draft; }],
  fork: [(w) => { w.pull.head.repo.full_name = "x/kube-ops"; }],
  wrong_base: [(w) => { w.pull.base.ref = "release"; }],
  owner_reserved: [(w) => { w.pull.body = "MANDAT 12"; }, (w) => { w.pull.title = "docs: sous-mandat"; },
    (w) => { w.pull.body = "voir le_mandat"; },
    ...["ne pas merger", "NE PAS FUSIONNER", "**Do not merge** yet", "Ne **pas**\nmerger", "Don't merge", "Don’t merge", "DO-NOT-MERGE",
      "Ne pas encore merger", "Ne pas la merger"].flatMap((text) => [
      (w) => { w.pull.title = `docs: ${text}`; }, (w) => { w.pull.body = `Note. ${text} avant #1.`; },
      (w) => { w.events = [comment(text)]; }, (w) => { w.events = [comment(text, "Bot")]; }]),
    (w) => { w.events = [comment("MANDAT requis")]; }, (w) => { w.events = [comment("Reste soumise à mandat.")]; },
    (w) => { w.events = [comment("Relu.\n\n> **MANDAT requis**", "Bot")]; },
    // Ligne officielle « Merge réservé à Paul : », partout, d'un humain ou d'un bot.
    ...["Merge réservé à Paul : chemin réservé", "Fait.\n\n**Merge réservé à Paul** : secret", "- merge réservé à paul: x", "**Merge réservé à Paul** (chemin)", "Merge réservé à Paul.",
      "⚠️ Merge réservé à Paul : x", "1. Merge réservé à Paul", "- [x] Merge réservé à Paul", "- [ ] **Merge réservé à Paul**", "« Merge réservé à Paul : x »",
      "| `Merge réservé à Paul` |", "Merge\u00a0réservé à\u202fPaul\u00a0: x", "Merge réservé à **Paul**", "Merge réservé à Paul : x".normalize("NFD"),
      // Variantes de la ligne.
      "Fusion réservée à Paul", "**Fusion réservée à Paul :** chemin", "* FUSION RÉSERVÉE À PAUL", "MERGE RÉSERVÉ À PAUL", "Merge   réservé    à     Paul",
      "Merge **réservé** à Paul", "Merge : réservé à Paul", "Merge reserve a Paul", "Le merge est réservé à Paul.", "> La **fusion** est réservée à Paul : x"].flatMap((text) => [
      (w) => { w.pull.body = text; }, ...["User", "Bot"].map((type) => (w) => { w.events = [comment(text, type)]; })]),
    (w) => { w.pull.title = "Merge réservé à Paul : docs"; },
    ...["⚠️ MANDAT requis", "Mandat requis", "- [ ] MANDAT requis", "PR ouverte : **MANDAT** requis", "Blockers : aucun\n\nMandat requis"].map((text) => (w) => { w.events = [comment(text, "Bot")]; }),
    // Commentaires sur le diff (`pulls/{n}/comments`) ; non lus, ils retiennent.
    (w) => { w.comments = [{ body: "ok", user: { type: "User" } }, { body: "Ne pas merger.", user: { type: "User" } }]; },
    (w) => { w.comments = [{ body: "Merge réservé à Paul : secret", user: { type: "Bot" } }]; }, (w) => { w.comments = undefined; },
    // Un commentaire postérieur ne libère pas ; un texte illisible retient.
    (w) => { w.events = [comment("MANDAT requis"), comment("MANDAT levé, GO"), comment("ok")]; },
    (w) => { w.events = [comment(undefined)]; }, (w) => { w.events = [{ ...comment("Ne pas merger."), event: "reviewed" }]; }],
  not_mergeable: [(w) => { w.pull.mergeable = null; }, (w) => { w.pull.mergeable_state = "dirty"; }, (w) => { w.pull.mergeable_state = "behind"; }],
  base_behind: [(w) => { w.rules[3].parameters.strict_required_status_checks_policy = true; }],
  compare_unexpected: [(w) => { w.compare.status = "identical"; }, (w) => { w.main = undefined; }],
  path_outside_mandate: [(w) => { w.merge.files.push({ ...w.merge.files[0], filename: "AGENTS.md", removed: true }); },
    (w) => file(w, "docs/operations/factory-merge.md"), (w) => file(w, "docs/operations/nouveau.md"),
    (w) => file(w, "Docs/Operations/sous/dossier.txt"), (w) => file(w, "docs/operations/nouveau.md", { removed: true }), (w) => file(w, ".github/x.md"),
    (w) => file(w, "docs/architecture/\u017Fecrets-migration-spec.md"), (w) => file(w, "docs/architecture/\u212Aey.md")],
  // PLT-982 : une PR d'improver factice qui touche un juge, le test d'un juge, ou une skill avec
  // son test dans le même diff n'est pas mergée par script (merge humain).
  out_of_scope: [(w) => file(w, "docs/architecture/a.md", { additions: 401 }),
    (w) => file(w, "scripts/optio/factory-review-publish.mjs"), // juge
    (w) => file(w, "tests/harness/factory-review-publish-test.sh"), // test du juge
    (w) => file(w, "k8s/infrastructure/auth/x.yaml", { patch: "+a: 1" }), (w) => file(w, "renovate.json", { patch: "+{}" }),
    // Objet RBAC : par contenu, quel que soit le nom ; contenu inconnu = réservé.
    (w) => file(w, "k8s/applications/x/app.yaml", { patch: " kind: ClusterRoleBinding\n+a: 1" }),
    (w) => file(w, "k8s/applications/x/app.yaml")],
  // PLT-982 : une skill et un test ou une éval dans le même diff : pas de merge automatique.
  skill_and_test: [
    ...[[".agents/skills/x/SKILL.md", "evals/scenarios/x.json"], ["plugins/p/skills/x/SKILL.md", "agents/eval/skillopt/skills.json"],
      ["plugins/p/skills/x/SKILL.md", "agents/src/x.test.ts"], ["plugins/p/Skills/x/SKILL.md", "Tests/x.sh"],
      ["plugins/p/skills/x/SKILL.md", "agents/src/x.Test.ts"]]
      .map((names) => (w) => { w.merge.files = names.map((filename) => ({ ...w.merge.files[0], filename })); }),
    (w) => { w.merge.files = [{ ...w.merge.files[0], filename: ".agents/skills/repo-navigation/SKILL.md" },
      { ...w.merge.files[0], filename: "tests/harness/notes-test.sh" }]; },
    (w) => { w.merge.files = [{ ...w.merge.files[0], filename: "plugins/harness-core/skills/etat/SKILL.md" },
      { ...w.merge.files[0], filename: "tests/x.sh" }]; }],
  file_mode: [(w) => file(w, "docs/architecture/a.md", { mode: "120000" }),
    (w) => file(w, "scripts/x.sh", { mode: "100755", baseMode: "000000" }), // nouvel exécutable
    (w) => file(w, "scripts/x.sh", { mode: "100755", baseMode: "100644" }), // rendu exécutable
    (w) => file(w, "scripts/x.sh", { mode: "100755" }), // mode d'origine inconnu
    (w) => file(w, "scripts/x.sh", { mode: "120000", baseMode: "100755" })],
  binary_file: [(w) => file(w, "docs/architecture/a.md", { binary: true })],
  files_missing: [(w) => { w.merge.files = []; }],
  changes_requested: [
    (w) => { w.reviews = [review(1, "CHANGES_REQUESTED"), review(2, "COMMENTED"), review(3, "APPROVED", "other")]; },
    (w) => { w.reviews = [review(1, "DISMISSED")]; w.events = [dismissed(1, "changes_requested", "Bot")]; },
    (w) => { w.reviews = [review(1, "DISMISSED")]; }, // écartée sans trace : bloque
    (w) => { w.reviews = [review(1, "CHANGES_REQUESTED"), review(2, "DISMISSED")]; w.events = [dismissed(2, "approved", "Bot")]; },
  ],
  "check_not_green:factory-review": [
    (w) => { w.checks = w.checks.filter((c) => c.name !== "factory-review"); },
    (w) => { verdict(w).app.id = 15368; }, // même nom, autre App : faux verdict
    (w) => { verdict(w).head_sha = "b".repeat(40); }, // verdict d'une ancienne tête
    (w) => { verdict(w).conclusion = "neutral"; },
    (w) => { w.checks.push(check("factory-review", 6102460, { id: 11, conclusion: "failure" })); }, // revue refaite : défavorable
    (w) => { w.checks.push(check("factory-review", 6102460, { id: 11, status: "in_progress", conclusion: null })); },
  ],
  // Un succès de la voie locale n'est pas un verdict du modèle : le mergeur factory ne le merge pas.
  verdict_not_pass: [(w) => { verdict(w).output.title = "factory-review: verdict_not_approve"; },
    (w) => { Object.assign(verdict(w), { external_id: "local-review", output: { title: "factory-review: local_review_accepted" } }); }],
  // Suite d'une PR leurre sur le même SHA : son vert, plus récent, ne masque pas l'échec.
  "check_not_green:docs-required": [(w) => {
    required(w, "docs-required").conclusion = "failure";
    w.checks.push(check("docs-required", 15368, { id: 11, check_suite: { id: 99 } }));
  }],
  check_failed_or_pending: [(w) => { w.checks.push(check("semgrep", 15368, { conclusion: "failure" })); }],
  merge_lock_missing: [(w) => { w.rules.shift(); }],
  merger_can_bypass: [(w) => { w.rulesets[1].current_user_can_bypass = "pull_requests_only"; }, (w) => { delete w.rulesets[2].current_user_can_bypass; }],
  merge_lock_bypass_unexpected: [(w) => { w.rulesets[3].current_user_can_bypass = "always"; }],
  merge_lock_not_isolated: [(w) => { w.rules[1].ruleset_id = 3; }],
  "rule_missing:factory-review": [(w) => { w.rules[3].parameters.required_status_checks.shift(); }],
  "rule_missing:pull_request": [(w) => { w.rules.splice(1, 1); }],
};
for (const [code, cases] of Object.entries(refused)) {
  test(`refus ${code} (${cases.length}), pour chaque auteur admis`, () => {
    for (const author of POLICY.workers) cases.forEach((mutate, index) => {
      const w = world(author);
      mutate(w);
      assert.ok(evaluate(w).includes(code), `${author.login} ${code} cas ${index}: ${JSON.stringify(evaluate(w))}`);
    });
  });
}

test("une demande de changement levée par son auteur ou écartée par un humain ne bloque plus", () => {
  for (const [reviews, events] of [[[review(1, "CHANGES_REQUESTED"), review(2, "APPROVED")], []],
    [[review(1, "DISMISSED")], [dismissed(1, "changes_requested", "User")]]]) {
    assert.deepEqual(evaluate({ ...world(), reviews, events }), []);
  }
});
test("une revue qui réserve le merge retient la PR, quel que soit son état et sans la chronologie", () => {
  for (const state of ["COMMENTED", "CHANGES_REQUESTED", "DISMISSED", "APPROVED"]) for (const author of POLICY.workers) {
    const judge = (body) => evaluate({ ...world(author), reviews: [{ ...review(1, state), body }] }).includes("owner_reserved");
    for (const [body, want] of [["Ne pas merger", true], ["Merge réservé à Paul : relecture", true], ["Relu, prêt.", false], ["", false], [null, false]]) assert.equal(judge(body), want, `${state} ${body}`);
  }
});
test("fin d'admission : SmadjaPaul admis avant, refusé dès l'instant et après ; date illisible refusée ; Optio inchangé", () => {
  const end = Date.parse("2027-01-31T23:59:00+01:00"); // 23:59 Europe/Paris (D-2026-12-22-08)
  for (const [now, expected] of [[end - 1, []], [end, ["author_expired"]], [end + 86400000, ["author_expired"]], [NaN, ["author_expired"]]]) {
    assert.deepEqual(evaluate(world(AGENT), POLICY, now), expected, String(now));
    assert.deepEqual(evaluate(world(WORKER), POLICY, now), [], String(now));
  }
  // Vide, nulle, texte, nombre, sans fuseau, jour seul, jour inexistant : jamais lues comme « sans limite ».
  for (const until of ["", null, undefined, "bientôt", end, "2027-01-31T22:59:00", "2027-01-31", "2027-02-31T22:59:00Z"]) {
    const policy = { ...POLICY, workers: [WORKER, { ...AGENT, until }] };
    assert.deepEqual(evaluate(world(AGENT), policy), ["author_expired"], String(until));
    assert.deepEqual(evaluate(world(WORKER), policy), [], String(until));
  }
  // Même fin dans les huit dépôts ; aucune pour Optio.
  const active = [...REGISTRY.entries.values()].filter((e) => e.enabled);
  assert.equal(active.length, 8);
  for (const e of active) assert.deepEqual(e.workers.map((w) => [w.login, w.until]), [[WORKER.login, undefined], [AGENT.login, AGENT.until]], e.repo);
});
test("contrat de pr-gate.sh --strict lu par le mergeur : 0 admise, 1 refusée (taille, chemin réservé, RBAC, patch absent), 2 entrée invalide", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "gate-contract-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const [pull, list] = ["pull.json", "files.json"].map((name) => path.join(dir, name));
  fs.writeFileSync(pull, JSON.stringify({ user: { login: "factory-merge" }, head: { ref: "optio/factory-merge" } }));
  const gate = (content, ...more) => {
    fs.writeFileSync(list, content);
    const { status, stdout, stderr } = spawnSync("bash", ["scripts/optio/pr-gate.sh", "--strict", "--pull", pull, "--files", list, ...more],
      { cwd: new URL("../../", import.meta.url), encoding: "utf8" });
    return { status, output: stdout + stderr };
  };
  const manifest = (patch, additions = 1, count = 1, name = "k8s/applications/x/app") => JSON.stringify(Array.from({ length: count }, (_, i) => ({ filename: `${name}${i}.yaml`, additions, deletions: 0, patch })));
  const plain = "+kind: Deployment";
  for (const content of [manifest(plain), manifest(plain, 400), manifest(plain, 1, 15)]) assert.equal(gate(content).status, 0);
  for (const [content, reason] of [[manifest(plain, 401), /401 lignes/], [manifest(plain, 1, 16), /16 fichiers/], [manifest(plain, 1, 1, "k8s/infrastructure/auth/x"), /FAIL: chemin réservé/],
    ...["Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding"].flatMap((kind) => [`+kind: ${kind}`, `+{"kind": "${kind}"}`]).map((patch) => [manifest(patch), /rbac par contenu\)/]),
    // L'API omet un patch trop gros ; git, lui, échoue au-delà de son tampon (test suivant).
    ...[undefined, null].map((patch) => [manifest(patch), /rbac par contenu, patch absent/])]) {
    const { status, output } = gate(content);
    assert.deepEqual([status, reason.test(output)], [1, true], output);
  }
  for (const args of [["pas du JSON"], ["[]"], [manifest(plain), "--files", path.join(dir, "absent")], [manifest(plain), "--inconnue"]]) assert.equal(gate(...args).status, 2, args.join(" "));
});
test("patch au-delà du tampon de git : lecture refusée, jamais un manifeste tronqué", (t) => {
  const big = `# ${"x".repeat(17 * 1024 * 1024)}\nkind: ClusterRole\n`;
  assert.throws(() => mergeTree(repository(t, { change: ({ write }) => write("k8s/a/big.yaml", big) })), /git_failed/);
});
test("une note d'architecture reste dans le mandat", () => {
  assert.equal(allowedPath("docs/architecture/note.md"), true);
});
test("mandat élargi : tout chemin non réservé", () => {
  assert.equal(allowedPath("k8s/applications/x/deployment.yaml"), true);
});
test("contrat avec le publieur : le titre d'un refus n'est jamais « pass »", async () => {
  const patches = [];
  const fetchImpl = async (url, options) => {
    if (options.method === "PATCH") patches.push(JSON.parse(options.body));
    return new Response(JSON.stringify(options.method === "POST" ? { id: 1, app: { id: 6102460, slug: "smadja-merge-gate" } } : {}));
  };
  await publish({ repo: REPO, pr: 7, head: HEAD, appId: 6102460, token: "test-token", fetchImpl, record: null });
  assert.match(patches[0].output.title, /^factory-review: (?!pass$)/);
});

// Dépôts réels : ce que le pod calcule. `change` écrit sur la branche, `moved` sur main après la séparation.
function repository(t, { change, moved, seed }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "merge-git-test-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const git = (...args) => execFileSync("git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", ...args], { encoding: "utf8" }).trim();
  const write = (name, text, mode = 0o644) => {
    fs.mkdirSync(path.dirname(path.join(dir, name)), { recursive: true });
    fs.writeFileSync(path.join(dir, name), text);
    fs.chmodSync(path.join(dir, name), mode);
  };
  const commit = (apply) => { apply({ git, write }); git("add", "-A"); git("commit", "-qm", "c"); return git("rev-parse", "HEAD"); };
  git("init", "-q", "-b", "main");
  const base = commit(() => { write("docs/a.md", "1\n2\n3\n4\n5\n6\n7\n8\n"); for (const [name, text] of Object.entries(seed ?? {})) write(name, ...[text].flat()); });
  git("switch", "-qc", "pr");
  const head = commit(change);
  git("switch", "-q", "main");
  return { dir, remote: dir, head, main: moved ? commit(moved) : base };
}
const edit = ({ write }) => write("docs/a.md", "1\n2\n3\n4\n5\n6\n7\nPR\n");

test("renommage sur main : l'édition suit le fichier hors mandat et la PR est refusée", (t) => {
  const repo = repository(t, { change: edit, moved: ({ git, write }) => { write("docs/runbooks/.keep", ""); git("mv", "docs/a.md", "docs/runbooks/AGENTS.md"); } });
  const merge = mergeTree(repo);
  assert.deepEqual(merge.files.map((f) => [f.filename, f.mode]), [["docs/runbooks/AGENTS.md", "100644"]]);
  assert.ok(evaluate({ ...world(), merge }).includes("path_outside_mandate"));
});
test("garde-fou de l'improver : la skill seule ou le test seul n'active pas skill_and_test", () => {
  const skillOnly = world();
  file(skillOnly, "plugins/harness-core/skills/etat/SKILL.md");
  assert.equal(evaluate(skillOnly).includes("skill_and_test"), false);
  const testOnly = world();
  file(testOnly, "tests/harness/notes-test.sh");
  assert.equal(evaluate(testOnly).includes("skill_and_test"), false);
  // Un nom qui ressemble à un test ou à une éval n'en est pas un.
  const lookalike = world();
  lookalike.merge.files = ["plugins/p/skills/x/SKILL.md", "docs/latest/evaluation.md", "src/contest.ts"]
    .map((filename) => ({ ...lookalike.merge.files[0], filename }));
  assert.equal(evaluate(lookalike).includes("skill_and_test"), false);
});
test("exécutable déjà exécutable dans main : accepté ; ajouté ou rendu exécutable : refusé (PLT-919)", (t) => {
  const seed = { "scripts/plain.sh": "echo 1\n", "scripts/run.sh": ["echo 1\n", 0o755] };
  const judge = (change) => {
    const merge = mergeTree(repository(t, { seed, change }));
    return { merge, refused: evaluate({ ...world(), merge }).includes("file_mode") };
  };
  const kept = judge(({ write }) => write("scripts/run.sh", "echo 2\n", 0o755));
  assert.deepEqual(kept.merge.files.map((f) => [f.filename, f.baseMode, f.mode]), [["scripts/run.sh", "100755", "100755"]]);
  assert.equal(kept.refused, false);
  assert.equal(judge(({ write }) => write("scripts/plain.sh", "echo 2\n", 0o755)).refused, true); // rendu exécutable
  assert.equal(judge(({ write }) => write("scripts/new.sh", "echo 2\n", 0o755)).refused, true); // nouvel exécutable
  assert.equal(judge(({ git }) => git("mv", "scripts/run.sh", "scripts/moved.sh")).refused, true); // renommage = ajout
});
test("RBAC jugé sur le fichier entier du merge réel : ligne éloignée, ajout, suppression, renommage", (t) => {
  const pad = "# x\n".repeat(40);
  // `rules:` : sans lui, git recopie `kind: Role` dans l'en-tête du bloc et un contexte court suffirait.
  const role = `kind: Role\nrules:\n${pad}verbs: [get]\n`;
  const seed = { "k8s/a/app.yaml": role, "k8s/a/web.yaml": `kind: Deployment\n${pad}replicas: 1\n` };
  const reserved = (change) => evaluate({ ...world(AGENT), merge: mergeTree(repository(t, { seed, change })) }).includes("out_of_scope");
  assert.equal(reserved(({ write }) => write("k8s/a/app.yaml", role.replace("[get]", "[get, list]"))), true);
  assert.equal(reserved(({ write }) => write("k8s/a/new.yml", "kind: ClusterRole\n")), true);
  assert.equal(reserved(({ write }) => write("k8s/a/new.json", '{"kind": "RoleBinding"}\n')), true);
  assert.equal(reserved(({ git }) => git("rm", "-q", "k8s/a/app.yaml")), true);
  assert.equal(reserved(({ git }) => git("mv", "k8s/a/app.yaml", "k8s/a/app.txt")), true);
  assert.equal(reserved(({ write }) => write("k8s/a/web.yaml", `kind: Deployment\n${pad}replicas: 2\n`)), false);
  const long = (n) => `kind: Role\nrules:\n${"#\n".repeat(1_000_001)}replicas: ${n}\n`; // objet RBAC à plus d'un million de lignes du changement : réservé
  assert.equal(evaluate({ ...world(AGENT), merge: mergeTree(repository(t, { seed: { "k8s/a/long.yaml": long(1) }, change: ({ write }) => write("k8s/a/long.yaml", long(2)) })) }).includes("out_of_scope"), true);
});
test("au-delà de 15 fichiers : refus, contenu des manifestes non lu ; à 15 il est lu", (t) => {
  for (const count of [15, 16]) {
    const merge = mergeTree(repository(t, { change: ({ write }) => { for (let i = 0; i < count; i += 1) write(`k8s/a/f${i}.yaml`, "kind: Deployment\n"); } }));
    assert.deepEqual([merge.files.length, merge.files.every((f) => "patch" in f), merge.files.some((f) => "patch" in f)], [count, count === 15, count === 15]);
    assert.equal(evaluate({ ...world(AGENT), merge }).includes("out_of_scope"), count === 16);
  }
});
test("conflit : aucun résultat ; binaire signalé", (t) => {
  assert.equal(mergeTree(repository(t, { change: edit, moved: ({ write }) => write("docs/a.md", "main\n") })), null);
  const odd = mergeTree(repository(t, { change: ({ write }) => { write("docs/b.md", "\0"); write("docs/c.md", "c\n"); } }));
  assert.deepEqual(odd.files.map((f) => [f.filename, f.binary, f.additions]), [["docs/b.md", true, 0], ["docs/c.md", false, 1]]);
});
test("ni pilote de merge, ni textconv, ni hook : aucune configuration extérieure n'est lue", (t) => {
  const repo = repository(t, { change: ({ git, write }) => { edit({ git, write }); write(".gitattributes", "*.md merge=evil diff=evil\n"); },
    moved: ({ write }) => write("docs/a.md", "main\n2\n3\n4\n5\n6\n7\n8\n") });
  const marker = path.join(repo.dir, "executed");
  const hostile = path.join(repo.dir, "hostile");
  fs.mkdirSync(hostile);
  fs.writeFileSync(path.join(hostile, "reference-transaction"), `#!/bin/sh\ntouch ${marker}\n`, { mode: 0o755 });
  fs.writeFileSync(path.join(hostile, ".gitconfig"), `[core]\n\thooksPath = ${hostile}\n[merge "evil"]\n\tdriver = touch ${marker}\n[diff "evil"]\n\ttextconv = touch ${marker}\n\tcommand = touch ${marker}\n`);
  const home = process.env.HOME;
  process.env.HOME = hostile;
  t.after(() => { process.env.HOME = home; });
  assert.deepEqual(mergeTree(repo).files.map((f) => f.filename), [".gitattributes", "docs/a.md"]);
  assert.equal(fs.existsSync(marker), false);
});
test("noms non UTF-8 : deux noms qui se décodent pareil échangeraient taille et drapeau binaire : refus", (t) => {
  const repo = repository(t, { change: edit });
  const git = (args, input) => execFileSync("git", ["-C", repo.dir, "-c", "user.name=t", "-c", "user.email=t@t", ...args], { input, encoding: "utf8" }).trim();
  const blob = git(["hash-object", "-w", "--stdin"], "x\n");
  const entry = (byte) => Buffer.concat([Buffer.from(`100644 ${blob}\tdocs/n`), Buffer.from([byte]), Buffer.from(".md\0")]);
  git(["read-tree", repo.main]);
  git(["update-index", "-z", "--index-info"], Buffer.concat([entry(0x80), entry(0x81)]));
  const head = git(["commit-tree", git(["write-tree"]), "-p", repo.main, "-m", "c"]);
  git(["update-ref", "refs/heads/odd", head]);
  assert.throws(() => mergeTree({ ...repo, head }), /path_not_utf8/);
});

test("recouvrement : fichier commun, même sans conflit ou renommé ; listes de tests exemptées en ajout seul", (t) => {
  const text = "a\nb\nc\nd\ne\n";
  const [after, before] = [`${text}pr\n`, `main\n${text}`];
  const overlap = (name, ours, theirs, other = name) => mergeTree(repository(t, { seed: { [name]: text },
    change: ({ write }) => write(name, ours), moved: ({ write }) => write(other, theirs) })).overlap;
  assert.equal(overlap("docs/b.md", after, before), true);
  assert.equal(overlap("docs/b.md", after, before, "docs/other.md"), false);
  const main = ({ write }) => write("docs/a.md", "main\n2\n3\n4\n5\n6\n7\n8\n");
  assert.equal(mergeTree(repository(t, { change: ({ git }) => git("mv", "docs/a.md", "docs/b.md"), moved: main })).overlap, true);
  for (const name of ["scripts/check-bash-tests.list", "scripts/check-bash-tests-ci.list"]) {
    assert.equal(overlap(name, after, before), false);
    // Ligne retirée ou changée d'un côté : recouvrement.
    assert.equal(overlap(name, after, "b\nc\nd\ne\n"), true);
    assert.equal(overlap(name, "a\nb\nc\nd\nE\n", before), true);
  }
});
