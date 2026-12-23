// Lance en parallele des sous-checks. Arguments :
//   <nom>                 script npm (`npm run <nom>`)
//   --bash-list <fichier> un test bash par ligne (commentaires # ignores), lance avec `bash <chemin>`
//   --jobs N              concurrence maximale (defaut : nombre de coeurs)
//   --first a,b,c         noms a demarrer en premier (les plus longs, pour reduire la duree totale)
// Memes scripts, memes commandes : aucun controle retire. Chaque sous-check ecrit son journal dans
// un dossier temporaire ; les journaux sont affiches groupes par sous-check, dans l'ordre d'origine,
// puis un resume trie par duree decroissante. Echec (code 1) si l'un echoue.
// CHECK_SHARD=i/n : ne joue que la part i de n (un element sur n, dans l'ordre de lancement) ; l'union des n parts est la liste entiere.
// SKIP_CHECKS (virgules) : sous-checks sautes par le workflow quand leur perimetre n'est pas touche.
// Les sous-checks bash doivent etre independants (mktemp, pas d'ecriture dans le depot, pas de port fixe) ;
// les rendus kustomize --enable-helm passent par scripts/lib/render-cache.sh (verrou par racine).
//
// PLT-867 : la porte se mesure. « GATE_CASE <nom> <ms> » par cas, puis « GATE_CASES=<n> » pour les durees depuis le precedent,
// sinon GATE_CASES_INCONSISTENT et porte rouge. « NOM=PASS cases=N » compte des assertions : publie a part (cases_legacy).
// La porte publie un bilan consolide et un manifeste JSON (GATE_MANIFEST=<chemin>).
import { spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, openSync, readFileSync, closeSync, writeFileSync } from "node:fs";
import { tmpdir, cpus } from "node:os";
import { dirname, join, normalize, resolve } from "node:path";

const root = new URL("..", import.meta.url).pathname;
const skipped = new Set((process.env.SKIP_CHECKS || "").split(",").map((x) => x.trim()).filter(Boolean));
let jobs = Number(process.env.CHECK_JOBS) || cpus().length;
let first = [];
const items = []; // { name, kind, cmd, args }
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  if (a === "--jobs") jobs = Number(argv[++i]);
  else if (a === "--first") first = argv[++i].split(",").filter(Boolean);
  else if (a === "--bash-list") {
    const lines = readFileSync(join(root, argv[++i]), "utf8").split("\n").map((l) => l.trim()).filter((l) => l && !l.startsWith("#"));
    for (const l of lines.map((l) => normalize(l))) items.push({ name: l, kind: "bash", cmd: "bash", args: [l] });
  } else items.push({ name: a, kind: "npm", cmd: "npm", args: ["run", a] });
}
// Un nom en double écraserait le journal et le résultat du premier.
const doubles = [...new Set(items.map((it) => it.name).filter((n, i, all) => all.indexOf(n) !== i))];
if (doubles.length) {
  console.error(`run-checks-parallel: sous-check en double : ${doubles.join(", ")}`);
  process.exit(1);
}
let todo = items.filter((it) => !skipped.has(it.name));
for (const n of skipped) if (items.some((it) => it.name === n)) console.log(`SKIPPED (perimetre non touche): ${n}`);
if (todo.length === 0) {
  console.error("run-checks-parallel: aucun sous-check a executer");
  process.exit(1);
}
const rank = (it) => { const k = first.indexOf(it.name); return k < 0 ? first.length : k; };
const order = new Map(todo.map((it, i) => [it.name, i]));
let queue = [...todo].sort((a, b) => rank(a) - rank(b) || order.get(a.name) - order.get(b.name));
const shard = process.env.CHECK_SHARD;
if (shard) {
  const [, i, n] = (shard.match(/^([1-9]\d*)\/([1-9]\d*)$/) ?? []).map(Number);
  if (!(i <= n)) {
    console.error(`run-checks-parallel: CHECK_SHARD invalide : ${shard}`);
    process.exit(1);
  }
  queue = queue.filter((_, k) => k % n === i - 1);
  const mine = new Set(queue);
  todo = todo.filter((it) => mine.has(it));
  if (todo.length === 0) {
    console.error(`run-checks-parallel: part ${shard} vide`);
    process.exit(1);
  }
  console.log(`CHECK_SHARD ${shard} : ${todo.length} sous-checks`);
}

const dir = mkdtempSync(join(tmpdir(), "npm-check-"));
const started = Date.now();
const results = new Map();
const runOne = (it) => {
  const log = join(dir, `${it.name.replace(/[^A-Za-z0-9_.-]/g, "_")}.log`);
  const fd = openSync(log, "w");
  const t0 = Date.now();
  const child = spawn(it.cmd, it.args, { cwd: root, stdio: ["ignore", fd, fd], env: { ...process.env, CHECK_SHARD: undefined } });
  return new Promise((resolve) => {
    const done = (code) => {
      closeSync(fd);
      results.set(it.name, { name: it.name, kind: it.kind, code, ms: Date.now() - t0, log });
      resolve();
    };
    child.on("error", () => done(127));
    child.on("close", (code) => done(code ?? 1));
  });
};
const worker = async () => {
  while (queue.length) await runOne(queue.shift());
};
await Promise.all(Array.from({ length: Math.max(1, Math.min(jobs, todo.length)) }, worker));

// PLT-867 : lecture de l'instrumentation publiee par un sous-check.
const parseInstrumentation = (text) => {
  // Compteur de cas mesures : somme des « GATE_CASES=<n> » (publies par gate_cases).
  const explicit = [...text.matchAll(/^GATE_CASES=(\d+)\s*$/gm)];
  const cases = explicit.length ? explicit.reduce((s, m) => s + Number(m[1]), 0) : null;
  // Compteur historique « NOM=PASS cases=N » (assertions) : jamais compare aux durees ni somme avec elles.
  const legacy = text.match(/^[A-Z0-9_]+=PASS\b[^\n]*?\bcases=(\d+)/m);
  const cases_legacy = legacy ? Number(legacy[1]) : null;
  const caseTimings = [...text.matchAll(/^GATE_CASE (.+) (\d+)\s*$/gm)].map((m) => ({ name: m[1].trim(), duration_ms: Number(m[2]) }));
  // Chaque compteur vaut les durees publiees depuis le precedent, et aucune duree ne reste sans compteur.
  let pending = 0, cases_consistent = true;
  for (const [, n] of text.matchAll(/^GATE_CASE(?:S=(\d+)| .+ \d+)\s*$/gm)) {
    if (n === undefined) pending += 1;
    else { cases_consistent &&= Number(n) === pending; pending = 0; }
  }
  cases_consistent &&= pending === 0;
  return { cases, cases_legacy, case_timings: caseTimings, cases_consistent };
};

const ordered = todo.map((it) => results.get(it.name));
let failed = 0;
for (const r of ordered) {
  console.log(`\n::group::${r.name} (${(r.ms / 1000).toFixed(1)}s, rc=${r.code})`);
  process.stdout.write(readFileSync(r.log, "utf8"));
  console.log("::endgroup::");
  if (r.code !== 0) failed += 1;
}
console.log(`\nRESUME sous-checks (duree en secondes, jobs=${jobs}, tries par duree) :`);
for (const r of [...ordered].sort((a, b) => b.ms - a.ms)) console.log(`  ${r.code === 0 ? "OK  " : "FAIL"} ${(r.ms / 1000).toFixed(1).padStart(7)}s  ${r.name}`);
const sum = ordered.reduce((s, r) => s + r.ms, 0);
console.log(`total wall ${((Date.now() - started) / 1000).toFixed(1)}s (somme sequentielle ${(sum / 1000).toFixed(1)}s), echecs=${failed}/${ordered.length}`);

// PLT-867 : bilan consolide et manifeste de la porte.
const checks = ordered.map((r) => {
  const instr = parseInstrumentation(readFileSync(r.log, "utf8"));
  return { name: r.name, kind: r.kind, rc: r.code, duration_ms: r.ms, ...instr, cases_reported: instr.cases !== null && instr.cases_consistent };
});
const reported = checks.filter((c) => c.cases_reported);
const inconsistent = checks.filter((c) => !c.cases_consistent);
const totals = {
  checks: checks.length,
  ok: checks.filter((c) => c.rc === 0).length,
  failed,
  cases: reported.reduce((s, c) => s + c.cases, 0),
  cases_legacy: checks.reduce((s, c) => s + (c.cases_legacy ?? 0), 0),
  cases_reported: reported.length,
  cases_unknown: checks.length - reported.length,
  case_timings: checks.reduce((s, c) => s + c.case_timings.length, 0),
  cases_inconsistent: inconsistent.length,
};
const manifest = {
  schema: "kube-ops/gate-manifest/v1",
  generated_at: new Date().toISOString(),
  jobs,
  wall_ms: Date.now() - started,
  sequential_ms: sum,
  totals,
  checks,
};
console.log(
  `GATE_BILAN wall_ms=${manifest.wall_ms} sequential_ms=${manifest.sequential_ms} checks=${totals.checks} ok=${totals.ok} failed=${totals.failed} cases=${totals.cases} cases_legacy=${totals.cases_legacy} cases_reported=${totals.cases_reported} cases_unknown=${totals.cases_unknown} case_timings=${totals.case_timings} cases_inconsistent=${totals.cases_inconsistent}`,
);
const slowestCases = checks
  .flatMap((c) => c.case_timings.map((t) => ({ name: `${c.name}#${t.name}`, duration_ms: t.duration_ms })))
  .sort((a, b) => b.duration_ms - a.duration_ms)
  .slice(0, 5);
if (slowestCases.length) console.log(`GATE_SLOWEST_CASES ${slowestCases.map((s) => `${s.name}=${(s.duration_ms / 1000).toFixed(1)}s`).join(" ")}`);
for (const c of inconsistent) console.log(`GATE_CASES_INCONSISTENT check=${c.name} cases=${c.cases ?? "absent"} case_timings=${c.case_timings.length}`);
const manifestPath = process.env.GATE_MANIFEST;
let manifestFailed = false;
if (manifestPath) {
  try {
    mkdirSync(dirname(resolve(manifestPath)), { recursive: true });
    writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
  } catch (err) {
    console.error(`GATE_MANIFEST=FAIL reason=write_failed path=${manifestPath}`);
    manifestFailed = true;
  }
}
console.log("\n::group::GATE_MANIFEST");
console.log(JSON.stringify(manifest, null, 2));
console.log("::endgroup::");
// Jamais process.exit() ici : il couperait la sortie encore en attente dans un tube (journal de CI).
process.exitCode = failed || inconsistent.length || manifestFailed ? 1 : 0;
