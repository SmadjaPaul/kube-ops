#!/usr/bin/env node
/**
 * PLT-811 : banc de mesure de la recherche du second brain (notes Markdown).
 * Pertinence, latence et RAM de la recherche native (« All words », insensibilite aux
 * accents) sur un corpus fictif deterministe FR/EN, comparaison QMD facultative.
 * Garde-fous : aucun reseau, aucun secret, ecriture limitee a --work-dir, index local
 * par tenant, refus fail-closed d'un corpus sensible, aucune surface MCP.
 * Rapport : docs/operations/second-brain-search-measurement-2026-12-08.md
 */
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

export const THRESHOLDS = { ndcgGain: 0.05, latencyRatio: 2, rssRatio: 1.5, p95BudgetMs: 250 };
const SENSITIVE_MARKERS = ['.ssh', '.aws', '.gnupg', '.netrc', 'id_rsa', 'id_ed25519', '.env', 'secrets', 'credentials', 'kubeconfig'];
const FILLER = { fr: ['A relire plus tard.', 'Brouillon de travail.', 'Idee a creuser.', 'Resume de la discussion.'],
  en: ['To review later.', 'Working draft.', 'Idea to dig into.', 'Summary of the discussion.'] };
// id | libelle fr | libelle en | vocabulaire fr | vocabulaire en | paraphrase fr | paraphrase en
const TOPICS = [
  ['sauvegarde', 'Sauvegarde et restauration', 'Backup and restore', 'sauvegarde restauration instantané disque reprise', 'backup restore snapshot disk recovery', 'comment retrouver mes fichiers apres un incident majeur', 'how do I get my files back after a major outage'],
  ['reseau', 'Réseau et dns', 'Network and traffic', 'réseau dns pare-feu sous-réseau passerelle', 'network firewall gateway ethernet latency', 'pourquoi la connexion echoue dans mon salon', 'why does the connection drop in my living room'],
  ['supervision', 'Supervision et alertes', 'Monitoring and alerts', 'supervision métrique alerte tableau seuil', 'monitoring metric alert dashboard threshold', 'comment savoir si un service plante la nuit', 'how do I know if a service crashes at night'],
  ['secrets', 'Secrets et identifiants', 'Credentials and keys', 'secret jeton certificat rotation coffre', 'password signature envelope vault keyring', 'ou sont rangees mes identifiants de connexion', 'where do I keep my login credentials'],
  ['deploiement', 'Déploiement des versions', 'Release deployment', 'déploiement version pipeline image environnement', 'release rollout container staging artifact', 'comment mettre en service une nouvelle version', 'how to put a new version live'],
  ['cuisine', 'Cuisine et recettes', 'Cooking and recipes', 'recette ingrédient cuisson four portion', 'recipe baking whisk dough serving', 'quelle température pour un gâteau maison', 'what temperature for a homemade cake'],
  ['lecture', 'Lecture et bibliothèque', 'Reading and library', 'livre auteur chapitre citation bibliothèque', 'book author chapter quote library', 'ou trouver un passage memorable d un roman', 'where to find a memorable passage in a novel'],
  ['voyage', 'Voyage et itinéraires', 'Travel and routes', 'voyage itinéraire hôtel train trajet', 'travel route lodging rail ticket', 'comment organiser un sejour de trois jours', 'how to plan a three day trip'],
  ['sport', 'Sport et entraînement', 'Sport and training', 'course entraînement fraction récupération podcast', 'running training interval recovery episode', 'comment ameliorer mes series de fraction', 'how to improve my running sessions'],
  ['jardin', 'Jardin et semis', 'Garden and seedlings', 'jardin semis arrosage récolte terre', 'garden seedling watering harvest soil', 'quand repiquer les jeunes pousses', 'when to plant out the young shoots'],
].map(([id, fr, en, wfr, wen, pfr, pen]) => ({ id, fr, en, wfr: wfr.split(' '), wen: wen.split(' '), pfr, pen }));
/** Retire les diacritiques (NFD puis suppression des marques combinantes). */
export function fold(text) {
  return [...text.normalize('NFD')].filter((ch) => { const code = ch.codePointAt(0); return code < 0x300 || code > 0x36f; }).join('');
}
export function tokenize(text) {
  return fold(text).toLowerCase().split(/[^a-z0-9]+/).filter((t) => t.length >= 2);
}
/** Formes flechies couvertes : pluriels -s/-es/-ies seulement (sous-ensemble amont). */
export function stem(token) {
  if (token.length > 5 && token.endsWith('ies')) return `${token.slice(0, -3)}y`;
  if (token.length > 4 && /(?:ses|xes|zes|ches|shes)$/.test(token)) return token.slice(0, -2);
  if (token.length > 3 && token.endsWith('s') && !token.endsWith('ss')) return token.slice(0, -1);
  return token;
}
const rawParts = (text) => text.toLowerCase().split(/[^A-Za-zÀ-ÿ]+/).filter((t) => t.length >= 2);
// Corpus fictif deterministe : 10 sujets, 5 sous-sujets, FR/EN alternes. Chaque note porte
// son sous-sujet dans le titre (poids fort) et cite un mot du sujet precedent (distracteur).
export function buildCorpus(size, seed = 811) {
  const notes = [];
  for (let i = 0; i < size; i += 1) {
    const index = i % TOPICS.length;
    const topic = TOPICS[index];
    const rank = Math.floor(i / TOPICS.length);
    const lang = rank % 2 === 0 ? 'fr' : 'en';
    const words = lang === 'fr' ? topic.wfr : topic.wen;
    const previous = TOPICS[(index + TOPICS.length - 1) % TOPICS.length];
    const other = lang === 'fr' ? previous.wfr : previous.wen;
    const sub = (index + rank + seed) % words.length;
    const body = [`${words[sub]} ${words[sub]}`, `${words[sub]} ${words[0]}`, `${words[0]} ${other[sub]}`, `${other[sub]} note`]
      .map((line, p) => `${line} - ${FILLER[lang][p % 4]}`).join('\n\n');
    notes.push({ id: `n${String(i + 1).padStart(4, '0')}`, topic: topic.id, subtopic: words[sub], lang,
      title: `${lang === 'fr' ? topic.fr : topic.en} : ${words[sub]}`, tags: [topic.id, lang],
      day: new Date(Date.UTC(2026, 0, 1 + (i % 300))).toISOString().slice(0, 10), body });
  }
  return notes;
}
// Requetes : par sujet et par langue, une lexicale (sous-sujet saisi sans accent) et une
// paraphrase (aucun mot partage). Pertinence : meme sujet, meme langue, meme sous-sujet.
export function buildQueries(notes) {
  const queries = [];
  for (const topic of TOPICS) {
    for (const lang of ['fr', 'en']) {
      const words = lang === 'fr' ? topic.wfr : topic.wen;
      queries.push({ id: `${topic.id}-${lang}-lexical`, kind: 'lexical', lang, topic: topic.id, subtopic: words[1], text: `${fold(words[1])} note` });
      queries.push({ id: `${topic.id}-${lang}-paraphrase`, kind: 'paraphrase', lang, topic: topic.id, text: lang === 'fr' ? topic.pfr : topic.pen });
    }
  }
  for (const query of queries) {
    const same = notes.filter((n) => n.topic === query.topic && n.lang === query.lang);
    query.relevant = new Set(same.filter((n) => !query.subtopic || n.subtopic === query.subtopic).map((n) => n.id));
    query.cross = new Set(notes.filter((n) => n.topic === query.topic && n.lang !== query.lang).map((n) => n.id));
  }
  return queries;
}
/** Index inversee en memoire : poids titre x3, tags x2, corps x1. */
export function buildIndex(notes) {
  const postings = new Map();
  const raws = new Map();
  for (const note of notes) {
    const rawTokens = new Set();
    for (const [text, weight] of [[note.title, 3], [note.tags.join(' '), 2], [note.body, 1]]) {
      for (const raw of rawParts(text)) rawTokens.add(raw);
      for (const token of tokenize(text)) {
        const key = stem(token);
        if (!postings.has(key)) postings.set(key, new Map());
        const perNote = postings.get(key);
        const entry = perNote.get(note.id) || { w: 0, title: 0 };
        entry.w += weight;
        if (weight === 3) entry.title += 1;
        perNote.set(note.id, entry);
      }
    }
    raws.set(note.id, rawTokens);
  }
  return { postings, raws };
}
/** Recherche « All words » : tous les mots de la requete doivent etre presents. */
export function searchIndex(index, query, k = 10) {
  const rawByStem = new Map();
  for (const raw of rawParts(query)) {
    const key = stem(tokenize(raw)[0] || '');
    if (key && !rawByStem.has(key)) rawByStem.set(key, raw);
  }
  const stems = [...rawByStem.keys()];
  let candidates = null;
  for (const key of stems) {
    const perNote = index.postings.get(key);
    if (!perNote) return [];
    const ids = new Set(perNote.keys());
    candidates = candidates === null ? ids : new Set([...candidates].filter((id) => ids.has(id)));
    if (!candidates.size) return [];
  }
  const scored = [...(candidates || [])].map((id) => {
    let score = 0;
    for (const key of stems) {
      const entry = index.postings.get(key).get(id);
      score += entry.w + 2 * entry.title + (index.raws.get(id).has(rawByStem.get(key)) ? 1 : 0);
    }
    return { id, score };
  });
  scored.sort((a, b) => (b.score - a.score) || (a.id < b.id ? -1 : 1));
  return scored.slice(0, k).map((hit) => hit.id);
}
export function scoreQueries(queries, retrieved) {
  const rows = queries.map((query, position) => {
    const found = retrieved[position];
    const dcg = found.reduce((sum, id, rank) => sum + (query.relevant.has(id) ? 1 / Math.log2(rank + 2) : 0), 0);
    const ideal = Array.from({ length: Math.min(query.relevant.size, 10) }, (_, rank) => 1 / Math.log2(rank + 2));
    const first = found.findIndex((id) => query.relevant.has(id));
    return { recall: found.filter((id) => query.relevant.has(id)).length / Math.max(query.relevant.size, 1),
      crossRecall: found.filter((id) => query.cross.has(id)).length / Math.max(query.cross.size, 1),
      ndcg: ideal.length ? dcg / ideal.reduce((sum, value) => sum + value, 0) : 0,
      mrr: first < 0 ? 0 : 1 / (first + 1) };
  });
  const mean = (list, key) => (list.length ? list.reduce((sum, row) => sum + row[key], 0) / list.length : 0);
  const group = (list) => ({ queries: list.length, recall: mean(list, 'recall'), crossRecall: mean(list, 'crossRecall'), ndcg: mean(list, 'ndcg'), mrr: mean(list, 'mrr') });
  return { overall: group(rows), lexical: group(rows.filter((_, i) => queries[i].kind === 'lexical')), paraphrase: group(rows.filter((_, i) => queries[i].kind === 'paraphrase')) };
}
function percentile(values, ratio) {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted.length ? sorted[Math.min(sorted.length - 1, Math.ceil(ratio * sorted.length) - 1)] : 0;
}
export function assertCorpusSafe(dir) {
  const marker = readdirSync(dir, { withFileTypes: true }).find((entry) => SENSITIVE_MARKERS.includes(entry.name));
  if (marker) throw new Error(`sensitive_marker_in_corpus marker=${marker.name}`);
  return true;
}
export function corpusDigest(notes) {
  const payload = notes.map((note) => `${note.id}:${note.title}:${note.body}\n`).join('');
  return `sha256:${createHash('sha256').update(payload).digest('hex')}`;
}
export function writeCorpus(notes, corpusDir) {
  mkdirSync(corpusDir, { recursive: true });
  for (const note of notes) writeFileSync(join(corpusDir, `${note.id}.md`), `---\ntitle: ${note.title}\ntags: [${note.tags.join(', ')}]\ndate: ${note.day}\n---\n\n${note.body}\n`);
  return corpusDir;
}
export async function runMeasured(command, args, options = {}) {
  const started = process.hrtime.bigint();
  const child = spawn(command, args, { ...options, stdio: ['ignore', 'pipe', 'pipe'] });
  let stdout = '';
  let stderr = '';
  child.stdout.on('data', (chunk) => { stdout += chunk; });
  child.stderr.on('data', (chunk) => { stderr += chunk; });
  let peakKb = 0;
  const timer = setInterval(() => {
    try {
      peakKb = Math.max(peakKb, Number(readFileSync(`/proc/${child.pid}/status`, 'utf8').match(/VmHWM:\s+(\d+)/)?.[1] || 0));
    } catch { /* processus termine */ }
  }, 25);
  const status = await new Promise((done) => child.on('close', (code) => done(code)));
  clearInterval(timer);
  return { status, stdout, stderr, ms: Number(process.hrtime.bigint() - started) / 1e6, peakRssMib: peakKb ? peakKb / 1024 : null };
}
/** Valeur injectee dans une commande shell : quotee, jamais interpretee par le shell. */
export const shellQuote = (value) => `'${String(value).replace(/'/g, "'\\''")}'`;
export const expand = (template, values) => template.replace(/\{(\w+)\}/g, (match, key) => (Object.hasOwn(values, key) ? shellQuote(values[key]) : match));
export async function measureQmd({ setup, command, corpusDir, tenant, queries, workDir }) {
  if (!setup || !command) return { status: 'BLOCKED', reason: 'qmd_not_configured' };
  const values = { corpus: corpusDir, tenant, work: workDir };
  const prepared = await runMeasured('/bin/sh', ['-c', expand(setup, values)], { timeout: 1800000 });
  if (prepared.status !== 0) return { status: 'BLOCKED', reason: 'qmd_setup_failed', detail: prepared.stderr.slice(0, 200) };
  const retrieved = [];
  const latencies = [];
  let peakRssMib = 0;
  for (const query of queries) {
    const run = await runMeasured('/bin/sh', ['-c', expand(command, { ...values, query: query.text })], { timeout: 600000 });
    if (run.status !== 0) return { status: 'BLOCKED', reason: 'qmd_search_failed', detail: run.stderr.slice(0, 200) };
    retrieved.push([...new Set([...run.stdout.matchAll(/([A-Za-z0-9._-]+\.md)/g)].map((m) => m[1].replace(/\.md$/, '')))].slice(0, 10));
    latencies.push(run.ms);
    peakRssMib = Math.max(peakRssMib, run.peakRssMib || 0);
  }
  return { status: 'PASS', relevance: scoreQueries(queries, retrieved), ram_mib: { peak: peakRssMib, measured: peakRssMib > 0 },
    latency_ms: { p50: percentile(latencies, 0.5), p95: percentile(latencies, 0.95) }, index: { tenant, root: corpusDir } };
}
/** Decision fail-closed : QMD n'est active que si un gain est demontre ET tenu sous les seuils. */
export function decide(engines, thresholds = THRESHOLDS) {
  const native = engines.native;
  const qmd = engines.qmd;
  if (!native || native.status !== 'PASS') return { qmd: 'not_enabled', reason: 'native_measurement_failed' };
  if (!qmd || qmd.status !== 'PASS') return { qmd: 'not_enabled', reason: `qmd_not_measured:${(qmd && qmd.reason) || 'absent'}` };
  const gain = qmd.relevance.overall.ndcg - native.relevance.overall.ndcg;
  const checks = { ndcgGain: gain >= thresholds.ndcgGain,
    latency: qmd.latency_ms.p95 <= Math.min(native.latency_ms.p95 * thresholds.latencyRatio, thresholds.p95BudgetMs),
    // Un pic RSS non mesure (absent ou 0) ne vaut pas seuil tenu : QMD reste ecarte.
    ram: qmd.ram_mib.measured === true && qmd.ram_mib.peak <= native.ram_mib.peak * thresholds.rssRatio };
  return { qmd: Object.values(checks).every(Boolean) ? 'enabled' : 'not_enabled', gain, checks, thresholds };
}
function measureNative(notes, queries) {
  const baseline = process.memoryUsage().rss / 1048576;
  const started = process.hrtime.bigint();
  const index = buildIndex(notes);
  const buildMs = Number(process.hrtime.bigint() - started) / 1e6;
  const retrieved = [];
  const latencies = [];
  for (const query of queries) {
    const began = process.hrtime.bigint();
    retrieved.push(searchIndex(index, query.text, 10));
    latencies.push(Number(process.hrtime.bigint() - began) / 1e6);
  }
  return { status: 'PASS', relevance: scoreQueries(queries, retrieved),
    latency_ms: { p50: percentile(latencies, 0.5), p95: percentile(latencies, 0.95) }, ram_mib: { baseline, peak: process.resourceUsage().maxRSS / 1024 },
    index: { terms: index.postings.size, build_ms: buildMs, digest: corpusDigest(notes) } };
}
export async function runBench(options = {}) {
  const size = Number(options.size || 100);
  const seed = Number(options.seed || 811);
  const tenant = options.tenant || 'default';
  if (!/^[A-Za-z0-9][\w.-]{0,63}$/.test(tenant)) throw new Error('invalid_tenant');
  const workDir = resolve(options.workDir || mkdtempSync(join(tmpdir(), 'second-brain-bench-')));
  mkdirSync(workDir, { recursive: true });
  const notes = buildCorpus(size, seed);
  const queries = buildQueries(notes);
  const corpusDir = writeCorpus(notes, join(workDir, 'corpus', tenant));
  assertCorpusSafe(corpusDir);
  const native = measureNative(notes, queries);
  const qmd = await measureQmd({ setup: options.qmdSetup, command: options.qmdCommand, corpusDir, tenant, queries, workDir });
  const manifestDir = join(workDir, 'index', tenant);
  mkdirSync(manifestDir, { recursive: true });
  const digest = corpusDigest(notes);
  const manifest = { tenant, engine: 'native', notes: notes.length, digest, seed, terms: native.index.terms, build_ms: native.index.build_ms };
  writeFileSync(join(manifestDir, 'manifest.json'), `${JSON.stringify(manifest)}\n`);
  return { ticket: 'PLT-811', thresholds: THRESHOLDS, engines: { native, qmd }, decision: decide({ native, qmd }),
    corpus: { size, seed, tenant, notes: notes.length, topics: TOPICS.length, queries: queries.length, digest },
    work_dir: workDir, manifest: join(manifestDir, 'manifest.json') };
}
const FLAGS = { '--corpus-size': 'size', '--seed': 'seed', '--tenant': 'tenant', '--work-dir': 'workDir', '--qmd-setup': 'qmdSetup', '--qmd-command': 'qmdCommand' };
export function parseArgs(argv) {
  const options = {};
  for (let i = 0; i < argv.length; i += 1) {
    const key = Object.hasOwn(FLAGS, argv[i]) ? FLAGS[argv[i]] : undefined;
    if (!key) throw new Error(`unknown_argument argument=${argv[i]}`);
    options[key] = argv[++i];
  }
  return options;
}
async function main() {
  const options = parseArgs(process.argv.slice(2));
  if (options.workDir) options.workDir = resolve(options.workDir);
  process.stdout.write(`${JSON.stringify(await runBench(options), null, 2)}\n`);
  return 0;
}
if (import.meta.url === `file://${process.argv[1]}`) {
  main().then((code) => process.exit(code)).catch((error) => {
    process.stderr.write(`SECOND_BRAIN_BENCH=FAIL reason=${error.message}\n`);
    process.exit(2);
  });
}
