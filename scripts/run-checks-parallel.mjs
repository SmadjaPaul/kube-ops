// Lance en parallele des sous-checks. Arguments :
//   <nom>                 script npm (`npm run <nom>`)
//   --bash-list <fichier> un test bash par ligne (commentaires # ignores), lance avec `bash <chemin>`
//   --jobs N              concurrence maximale (defaut : la borne du pod, voir plus bas)
//   --first a,b,c         noms a demarrer en premier (les plus longs, pour reduire la duree totale)
// Memes scripts, memes commandes : aucun controle retire. Chaque sous-check ecrit son journal dans
// un dossier temporaire ; les journaux sont affiches groupes par sous-check, dans l'ordre d'origine,
// puis un resume trie par duree decroissante. Echec (code 1) si l'un echoue.
// SKIP_CHECKS (virgules) : sous-checks sautes par le workflow quand leur perimetre n'est pas touche.
// Les sous-checks bash doivent etre independants (mktemp, pas d'ecriture dans le depot, pas de port fixe) ;
// les rendus kustomize --enable-helm passent par scripts/lib/render-cache.sh (verrou par racine).
//
// PLT-869 : la porte doit tourner dans un pod (pod d'agent, runner de CI), qui a une limite CPU,
// une limite memoire et un temps a tenir, et rendre compte de TOUS les controles et de leur duree.
// La concurrence par defaut est la borne du pod (quota CPU du cgroup, paralleles disponibles,
// place memoire libre du pod), pas le nombre de coeurs de l'hote. Chaque controle a un temps
// maximum et la porte un budget global : un controle bloque, tue ou jamais demarre est compte,
// pas perdu, et rendu avec son etat (OK, FAIL, TIMEOUT, KILLED, ERROR, NOT_RUN, NOT_ACCOUNTED) et
// sa duree. La porte est rouge des qu'un controle n'a pas reussi ; un signal l'arrete et tue les
// controles lances avec leur groupe de processus.
// Variables : CHECK_JOBS (concurrence imposee), CHECK_TIMEOUT_SECONDS (temps max d'un controle,
// defaut 1800), CHECK_DEADLINE_SECONDS (budget global, defaut 3600), CHECK_MEMORY_PER_CHECK_MIB
// (memoire par controle en parallele, defaut 512), CHECK_CGROUP_ROOT (limites du pod).
import { spawn } from "node:child_process";
import { mkdtempSync, openSync, readFileSync, closeSync, rmSync } from "node:fs";
import { tmpdir, availableParallelism } from "node:os";
import { join } from "node:path";

const root = new URL("..", import.meta.url).pathname;
const skipped = new Set((process.env.SKIP_CHECKS || "").split(",").map((x) => x.trim()).filter(Boolean));
const items = []; // { id, name, cmd, args }
const argv = process.argv.slice(2);
let jobsArg = null;
let first = [];
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  if (a === "--jobs") jobsArg = Number(argv[++i]);
  else if (a === "--first") first = argv[++i].split(",").filter(Boolean);
  else if (a === "--bash-list") {
    const lines = readFileSync(join(root, argv[++i]), "utf8").split("\n").map((l) => l.trim()).filter((l) => l && !l.startsWith("#"));
    for (const l of lines) items.push({ name: l, cmd: "bash", args: [l] });
  } else items.push({ name: a, cmd: "npm", args: ["run", a] });
}
items.forEach((it, id) => { it.id = id; });
let todo = items.filter((it) => !skipped.has(it.name));
for (const n of skipped) if (items.some((it) => it.name === n)) console.log(`SKIPPED (perimetre non touche): ${n}`);
if (todo.length === 0) {
  console.error("run-checks-parallel: aucun sous-check a executer");
  process.exit(1);
}
const skippedCount = items.filter((it) => skipped.has(it.name)).length;
const rank = (it) => { const k = first.indexOf(it.name); return k < 0 ? first.length : k; };
const order = new Map(todo.map((it, i) => [it.name, i]));
const queue = [...todo].sort((a, b) => rank(a) - rank(b) || order.get(a.name) - order.get(b.name));

// --- Bornes du pod ------------------------------------------------------------------
// Un pod a une limite CPU et une limite memoire, lues dans son cgroup ; la memoire est deja
// partagee avec les autres agents du pod.
const CGROUP_ROOT = process.env.CHECK_CGROUP_ROOT || "/sys/fs/cgroup";
const TIMEOUT_SECONDS = positiveEnv("CHECK_TIMEOUT_SECONDS", 1800);
const DEADLINE_SECONDS = positiveEnv("CHECK_DEADLINE_SECONDS", 3600);
const PER_CHECK_MIB = positiveEnv("CHECK_MEMORY_PER_CHECK_MIB", 512);

function positiveEnv(name, fallback) {
  const value = Number(process.env[name]);
  return Number.isFinite(value) && value > 0 ? value : fallback;
}

function readText(file) {
  try { return readFileSync(file, "utf8").trim(); } catch { return null; }
}

// cgroup v2 : le pod et les runners CI sont en hierarchie unifiee.
function cgroupNumber(file) {
  const text = readText(join(CGROUP_ROOT, file));
  if (text === null || text === "" || text === "max") return null;
  const value = Number(text);
  return Number.isFinite(value) ? value : null;
}

// Quota CPU du pod en coeurs (null : aucun quota lisible, donc pas de borne CPU).
function cpuQuota() {
  const text = readText(join(CGROUP_ROOT, "cpu.max"));
  if (text === null) return null;
  const [quota, period] = text.split(/\s+/);
  const q = Number(quota);
  const p = Number(period);
  return quota === "max" ? null : q > 0 && p > 0 ? q / p : null;
}

// Limite memoire du pod en octets (null : aucune limite lisible).
function memoryLimit() {
  const value = cgroupNumber("memory.max");
  return value !== null && value > 0 ? value : null;
}

// Memoire deja occupee par le pod, agents compris (null : illisible).
function memoryUsed() {
  const value = cgroupNumber("memory.current");
  return value !== null && value >= 0 ? value : null;
}

function mib(bytes) { return (bytes / 1024 / 1024).toFixed(0); }

function resolveBudget(planned, override) {
  const quota = cpuQuota();
  const limit = memoryLimit();
  const used = memoryUsed();
  const parallelism = availableParallelism();
  const byCpu = Math.max(1, Math.min(quota === null ? parallelism : Math.floor(quota), parallelism));
  const headroom = limit === null ? null : Math.max(0, limit - (used ?? 0));
  const byMem = headroom === null ? Infinity : Math.max(1, Math.floor(headroom / (PER_CHECK_MIB * 1024 * 1024)));
  const envJobs = Number(process.env.CHECK_JOBS);
  const explicit = override ?? (Number.isFinite(envJobs) && envJobs >= 1 ? envJobs : null);
  const wanted = explicit === null ? Math.min(planned, byCpu, byMem) : Math.min(explicit, planned);
  const jobs = Math.max(1, wanted);
  const source = explicit === null ? "pod" : override !== null ? "--jobs" : "CHECK_JOBS";
  return { jobs, source, quota, limit, used, parallelism };
}

const budget = resolveBudget(todo.length, Number.isFinite(jobsArg) && jobsArg >= 1 ? jobsArg : null);
const jobs = budget.jobs;

console.log(
  `CHECK_BUDGET checks=${items.length} skipped=${skippedCount} jobs=${jobs} source=${budget.source}` +
  ` cpu_quota=${budget.quota === null ? "none" : budget.quota.toFixed(2)} parallelism=${budget.parallelism}` +
  ` memory_limit=${budget.limit === null ? "none" : `${mib(budget.limit)}MiB`}` +
  ` memory_used=${budget.used === null ? "none" : `${mib(budget.used)}MiB`}` +
  ` per_check=${PER_CHECK_MIB}MiB timeout=${TIMEOUT_SECONDS}s deadline=${DEADLINE_SECONDS}s`
);

// --- Execution ----------------------------------------------------------------------
const dir = mkdtempSync(join(tmpdir(), "npm-check-"));
const started = Date.now();
const deadlineAt = started + DEADLINE_SECONDS * 1000;
const results = new Map();
const running = new Set();

const cleanup = () => {
  for (const child of running) {
    try { process.kill(-child.pid, "SIGKILL"); } catch { /* deja mort */ }
  }
  rmSync(dir, { recursive: true, force: true });
};
process.on("exit", cleanup);
// Un signal (fin de tache du pod, Ctrl-C) arrete la porte : les controles lances sont tues avec
// leur groupe de processus et le dossier des journaux disparait.
const onSignal = (signal) => {
  cleanup();
  process.exit(signal === "SIGINT" ? 130 : 143);
};
process.on("SIGTERM", () => onSignal("SIGTERM"));
process.on("SIGINT", () => onSignal("SIGINT"));

const runOne = (it) => {
  const log = join(dir, `${it.name.replace(/[^A-Za-z0-9_.-]/g, "_")}.log`);
  const t0 = Date.now();
  let fd = null;
  let child = null;
  try {
    fd = openSync(log, "w");
    // Le controle tourne dans son propre groupe de processus : un temps maximum tue aussi les
    // processus enfants qu'il a lances (un rendu bloque ne laisse pas d'orphelin dans le pod).
    child = spawn(it.cmd, it.args, { cwd: root, stdio: ["ignore", fd, fd], env: process.env, detached: true });
  } catch {
    // Un controle qui ne peut pas demarrer est compte (ERROR), jamais perdu.
    if (fd !== null) closeSync(fd);
    results.set(it.id, { name: it.name, status: "ERROR", code: 127, signal: null, reason: "spawn_failed", ms: Date.now() - t0, log: null });
    return Promise.resolve();
  }
  running.add(child);
  return new Promise((resolve) => {
    let timer = null;
    let hardTimer = null;
    let finished = false;
    let killed = null; // raison quand le lanceur a arrete le controle
    const killGroup = (signal) => {
      try { process.kill(-child.pid, signal); } catch { try { child.kill(signal); } catch { /* deja mort */ } }
    };
    const finish = (status, code, signal, reason) => {
      if (finished) return;
      finished = true;
      if (timer) clearTimeout(timer);
      if (hardTimer) clearTimeout(hardTimer);
      closeSync(fd);
      running.delete(child);
      results.set(it.id, { name: it.name, status, code, signal, reason, ms: Date.now() - t0, log });
      resolve();
    };
    child.on("error", () => finish("ERROR", 127, null, "spawn_failed"));
    child.on("close", (code, signal) => {
      if (killed) finish("TIMEOUT", null, signal, killed);
      else if (signal) finish("KILLED", null, signal, `signal:${signal}`);
      else finish(code === 0 ? "OK" : "FAIL", code ?? 1, null, null);
    });
    // Temps maximum du controle : le budget global du pod l'emporte s'il est plus court.
    const remaining = deadlineAt - Date.now();
    const limit = Math.max(1, Math.min(TIMEOUT_SECONDS * 1000, remaining));
    timer = setTimeout(() => {
      if (finished) return;
      // Le controle est peut-etre deja mort : son pid peut avoir ete recycle par le pod.
      if (child.exitCode !== null || child.signalCode !== null) return;
      killed = remaining <= TIMEOUT_SECONDS * 1000 ? "deadline" : "timeout";
      killGroup("SIGTERM");
      hardTimer = setTimeout(() => killGroup("SIGKILL"), 5000);
    }, limit);
  });
};

const worker = async () => {
  while (queue.length) {
    if (Date.now() >= deadlineAt) {
      // Budget global epuise : les controles non demarres sont comptes (NOT_RUN), pas joues.
      for (const it of queue.splice(0, queue.length)) {
        results.set(it.id, { name: it.name, status: "NOT_RUN", code: null, signal: null, reason: "deadline", ms: 0, log: null });
      }
      return;
    }
    await runOne(queue.shift());
  }
};
await Promise.all(Array.from({ length: Math.max(1, Math.min(jobs, todo.length)) }, worker));

// --- Restitution --------------------------------------------------------------------
const rcLabel = (r) => {
  if (r.status === "OK") return "0";
  if (r.status === "FAIL") return String(r.code);
  if (r.status === "TIMEOUT") return r.reason === "deadline" ? "deadline" : "timeout";
  if (r.status === "KILLED") return `signal:${r.signal}`;
  if (r.status === "ERROR") return "error";
  if (r.status === "NOT_ACCOUNTED") return "not_accounted";
  return "not_run";
};
const statusLabel = { OK: "OK", FAIL: "FAIL", TIMEOUT: "TIMEOUT", KILLED: "KILLED", ERROR: "ERROR", NOT_RUN: "NOTRUN", NOT_ACCOUNTED: "NOTACCT" };

const ordered = todo.map((it) => results.get(it.id) ?? {
  // Un controle planifie sans resultat est un defaut du lanceur, pas un budget epuise : il a son
  // propre etat, sinon la garde de comptabilite ne pourrait pas le voir.
  name: it.name, status: "NOT_ACCOUNTED", code: null, signal: null, reason: "not_accounted", ms: 0, log: null,
});
let failed = 0;
for (const r of ordered) {
  console.log(`\n::group::${r.name} (${(r.ms / 1000).toFixed(1)}s, rc=${rcLabel(r)})`);
  if (r.log) process.stdout.write(readFileSync(r.log, "utf8"));
  else console.log(`${statusLabel[r.status]} (${r.reason}) : controle non joue`);
  console.log("::endgroup::");
  if (r.status !== "OK") failed += 1;
}
console.log(`\nRESUME sous-checks (duree en secondes, jobs=${jobs}, source=${budget.source}) :`);
for (const r of [...ordered].sort((a, b) => b.ms - a.ms)) {
  const duration = r.log === null ? "     -" : (r.ms / 1000).toFixed(1).padStart(7);
  console.log(`  ${statusLabel[r.status].padEnd(7)} ${duration}s  ${r.name}`);
}
const sum = ordered.reduce((s, r) => s + r.ms, 0);
console.log(`total wall ${((Date.now() - started) / 1000).toFixed(1)}s (somme sequentielle ${(sum / 1000).toFixed(1)}s), echecs=${failed}/${ordered.length}`);

// Comptabilite : chaque controle planifie est rendu une fois, avec son etat et sa duree.
const counts = { OK: 0, FAIL: 0, TIMEOUT: 0, KILLED: 0, ERROR: 0, NOT_RUN: 0, NOT_ACCOUNTED: 0 };
for (const r of ordered) counts[r.status] += 1;
const accounted = ordered.length - counts.NOT_ACCOUNTED;
console.log(
  `COMPTES controls=${items.length} ok=${counts.OK} fail=${counts.FAIL} timeout=${counts.TIMEOUT}` +
  ` killed=${counts.KILLED} error=${counts.ERROR} not_run=${counts.NOT_RUN}` +
  ` not_accounted=${counts.NOT_ACCOUNTED} skipped=${skippedCount}`
);
if (accounted !== ordered.length || accounted + skippedCount !== items.length) {
  console.error(
    `run-checks-parallel: comptabilite incomplete, ${counts.NOT_ACCOUNTED} controle(s) planifie(s) sans resultat`
  );
  process.exit(2);
}
cleanup();
process.exit(failed ? 1 : 0);
