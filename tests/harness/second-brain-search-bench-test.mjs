import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { assertCorpusSafe, buildCorpus, buildIndex, corpusDigest, decide, measureQmd, runBench, searchIndex, shellQuote, stem, tokenize } from '../../scripts/second-brain-search-bench.mjs';

const workDir = () => fs.mkdtempSync(path.join(os.tmpdir(), 'second-brain-bench-test-'));
const engine = (ndcg, p95, peak) => ({ status: 'PASS', relevance: { overall: { ndcg } }, latency_ms: { p95 }, ram_mib: { peak } });

test('the corpus is deterministic and reproducible', () => {
  assert.equal(corpusDigest(buildCorpus(100)), corpusDigest(buildCorpus(100)));
  assert.notEqual(corpusDigest(buildCorpus(100)), corpusDigest(buildCorpus(100, 812)));
});
test('native search ignores accents, plurals and requires every word', () => {
  assert.deepEqual(tokenize('Récupération des données'), ['recuperation', 'des', 'donnees']);
  assert.equal(stem('sauvegardes'), 'sauvegarde');
  const index = buildIndex([
    { id: 'n1', title: 'Réseau et dns : passerelle', tags: ['reseau'], body: 'le pare-feu bloque le sous-réseau' },
    { id: 'n2', title: 'Cuisine et recettes : four', tags: ['cuisine'], body: 'temperature de cuisson' },
    { id: 'n3', title: 'Sauvegarde et restauration', tags: ['sauvegarde'], body: 'les sauvegardes des instances' }]);
  assert.deepEqual(searchIndex(index, 'reseau'), ['n1']);
  assert.deepEqual(searchIndex(index, 'sous reseau'), ['n1']);
  assert.deepEqual(searchIndex(index, 'sauvegarde'), ['n3']);
  assert.deepEqual(searchIndex(index, 'sous cuisson'), []);
});
test('a corpus carrying a sensitive marker is refused', () => {
  const dir = workDir();
  fs.writeFileSync(path.join(dir, 'id_rsa'), 'x');
  assert.throws(() => assertCorpusSafe(dir), /sensitive_marker_in_corpus marker=id_rsa/);
  assert.equal(assertCorpusSafe(workDir()), true);
});
test('the decision fails closed unless a gain is measured', () => {
  assert.deepEqual(decide({ native: engine(1, 1, 10), qmd: { status: 'BLOCKED', reason: 'qmd_cli_absent' } }),
    { qmd: 'not_enabled', reason: 'qmd_not_measured:qmd_cli_absent' });
  assert.equal(decide({ native: engine(1, 1, 10), qmd: engine(1.01, 1, 10) }).qmd, 'not_enabled');
  assert.equal(decide({ native: engine(1, 1, 10), qmd: engine(1.2, 100, 1000) }).qmd, 'not_enabled');
  assert.equal(decide({ native: engine(1, 1, 10), qmd: engine(1.2, 1.5, 12) }).qmd, 'enabled');
});
test('a QMD arm whose peak RSS is unmeasured never enables QMD', () => {
  const blind = { ...engine(1.2, 1.5, 12), ram_mib: { peak: 0, measured: false } };
  assert.equal(decide({ native: engine(1, 1, 10), qmd: blind }).qmd, 'not_enabled');
  assert.deepEqual(decide({ native: engine(1, 1, 10), qmd: blind }).checks.ram, false);
});
test('the bench measures both corpus sizes and reports QMD as not measured without a command', async () => {
  const dir = workDir();
  const report = await runBench({ size: 100, workDir: dir });
  assert.equal(report.engines.native.status, 'PASS');
  assert.equal(report.engines.native.relevance.lexical.ndcg, 1);
  assert.equal(report.engines.native.relevance.paraphrase.ndcg, 0);
  assert.equal(report.engines.qmd.status, 'BLOCKED');
  assert.equal(report.decision.qmd, 'not_enabled');
  assert.equal(fs.existsSync(report.manifest), true);
  assert.equal(fs.readdirSync(path.join(dir, 'corpus', 'default')).length, 100);
  const large = await runBench({ size: 1000, workDir: workDir() });
  assert.equal(large.engines.native.relevance.lexical.ndcg, 1);
  assert.notEqual(large.corpus.digest, report.corpus.digest);
});
test('the bench measures a provided QMD command and never enables QMD without a gain', async () => {
  const report = await runBench({ size: 100, workDir: workDir(), qmdSetup: 'true', qmdCommand: 'printf "n0001.md\\n"' });
  assert.equal(report.engines.qmd.status, 'PASS');
  assert.equal(report.decision.qmd, 'not_enabled');
});
test('a value injected in the QMD command is quoted, never interpreted by the shell', () => {
  assert.equal(shellQuote('note simple'), "'note simple'");
  assert.equal(shellQuote("c'est"), "'c'\\''est'");
});
test('a corpus word can never be executed by the shell of the QMD command', async () => {
  const dir = workDir();
  const injected = path.join(dir, 'injected.txt');
  const queries = [{ text: `x; printf INJECTED > ${injected}`, relevant: new Set(), cross: new Set(), kind: 'lexical' }];
  const result = await measureQmd({ setup: 'true', command: 'printf "%s" {query} > {work}/out.txt',
    corpusDir: path.join(dir, 'corpus'), tenant: 'default', queries, workDir: dir });
  assert.equal(result.status, 'PASS');
  assert.equal(fs.existsSync(injected), false);
  assert.equal(fs.readFileSync(path.join(dir, 'out.txt'), 'utf8'), `x; printf INJECTED > ${injected}`);
});
