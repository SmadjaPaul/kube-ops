// Lance en parallele des sous-checks. Arguments :
//   <nom>                 script npm (`npm run <nom>`)
//   --bash-list <fichier> un test bash par ligne (commentaires # ignores), lance avec `bash <chemin>`
//   --jobs N              concurrence maximale (defaut : nombre de coeurs)
//   --first a,b,c         noms a demarrer en premier (les plus longs, pour reduire la duree totale)
// Memes scripts, memes commandes : aucun controle retire. Chaque sous-check ecrit son journal dans
// un dossier temporaire ; les journaux sont affiches groupes par sous-check, dans l'ordre d'origine,
// puis un resume trie par duree decroissante. Echec (code 1) si l'un echoue.
// SKIP_CHECKS (virgules) : sous-checks sautes par le workflow quand leur perimetre n'est pas touche.
// Les sous-checks bash doivent etre independants (mktemp, pas d'ecriture dans le depot, pas de port fixe) ;
// les rendus kustomize --enable-helm passent par scripts/lib/render-cache.sh (verrou par racine).
//
// PLT-867 : la porte se mesure. Un sous-check publie son instrumentation sur sa sortie :
//   GATE_CASES=<n>          nombre de cas mesures (facultatif) ;
//   GATE_CASE <nom> <ms>    duree d'un cas (facultatif, repetable).
// Le compteur de cas mesures doit decrire exactement les durees publiees : sinon la porte
// signale GATE_CASES_INCONSISTENT et reste rouge. « NOM=PASS cases=N » compte des assertions :
// il est publie a part (cases_legacy), jamais compare aux durees. La porte publie
// aussi un bilan consolide et un manifeste JSON (GATE_MANIFEST=<chemin>).
import { spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, openSync, readFileSync, closeSync, writeFileSync } from "node:fs";
import { tmpdir, cpus } from "node:os";
import { dirname, join, resolve } from "node:path";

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
    for (const l of lines) items.push({ name: l, kind: "bash", cmd: "bash", args: [l] });
  } else items.push({ name: a, kind: "npm", cmd: "npm", args: ["run", a] });
}
let todo = items.filter((it) => !skipped.has(it.name));
for (const n of skipped) if (items.some((it) => it.name === n)) console.log(`SKIPPED (perimetre non touche): ${n}`);
if (todo.length === 0) {
  console.error("run-checks-parallel: aucun sous-check a executer");
  process.exit(1);
}
const rank = (it) => { const k = first.indexOf(it.name); return k < 0 ? first.length : k; };
const order = new Map(todo.map((it, i) => [it.name, i]));
const queue = [...todo].sort((a, b) => rank(a) - rank(b) || order.get(a.name) - order.get(b.name));

const dir = mkdtempSync(join(tmpdir(), "npm-check-"));
const started = Date.now();
const results = new Map();
const runOne = (it) => {
  const log = join(dir, `${it.name.replace(/[^A-Za-z0-9_.-]/g, "_")}.log`);
  const fd = openSync(log, "w");
  const t0 = Date.now();
  const child = spawn(it.cmd, it.args, { cwd: root, stdio: ["ignore", fd, fd], env: process.env });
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
  // Compteur de cas mesures : « GATE_CASES=<n> » (publie par gate_cases).
  const explicit = [...text.matchAll(/^GATE_CASES=(\d+)\s*$/gm)];
  const cases = explicit.length ? Number(explicit[explicit.length - 1][1]) : null;
  // Compteur historique « NOM=PASS cases=N » : il compte des assertions, pas des
  // cas mesures : il n'est jamais compare aux durees, jamais somme avec elles.
  const legacy = text.match(/^[A-Z0-9_]+=PASS\b[^\n]*?\bcases=(\d+)/m);
  const cases_legacy = legacy ? Number(legacy[1]) : null;
  const caseTimings = [...text.matchAll(/^GATE_CASE (.+) (\d+)\s*$/gm)].map((m) => ({ name: m[1].trim(), duration_ms: Number(m[2]) }));
  // Le compteur de cas mesures doit decrire exactement les durees publiees : un
  // compteur sans duree, ou un compteur qui ne vaut pas leur nombre, est faux.
  const cases_consistent = cases === null || cases === caseTimings.length;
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
  return { name: r.name, kind: r.kind, rc: r.code, duration_ms: r.ms, ...instr, cases_reported: instr.cases !== null };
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
for (const c of inconsistent) console.log(`GATE_CASES_INCONSISTENT check=${c.name} cases=${c.cases} case_timings=${c.case_timings.length}`);
const manifestPath = process.env.GATE_MANIFEST;
if (manifestPath) {
  try {
    mkdirSync(dirname(resolve(manifestPath)), { recursive: true });
    writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
  } catch (err) {
    console.error(`GATE_MANIFEST=FAIL reason=write_failed path=${manifestPath}`);
    process.exit(1);
  }
}
console.log("\n::group::GATE_MANIFEST");
console.log(JSON.stringify(manifest, null, 2));
console.log("::endgroup::");
process.exit(failed || inconsistent.length ? 1 : 0);
