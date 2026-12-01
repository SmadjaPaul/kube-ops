import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';

const cfg = JSON.parse(await readFile(new URL('../renovate.json', import.meta.url), 'utf8'));

// Job ponctuel de creation d arborescence : son template est immuable, une montee
// d image le rendrait different du Job vivant et Argo echouerait en ComparisonError.
const MEDIA_LAYOUT_JOB = 'k8s/applications/media/media-shared/media-layout-job.yaml';

test('Renovate global defaults : pas d automerge Renovate, CI obligatoire', () => {
  assert.equal(cfg.automerge, false);
  assert.equal(cfg.platformAutomerge, false);
  assert.equal(cfg.ignoreTests, false);
  assert.equal(cfg.internalChecksFilter, 'strict');
  assert.equal(cfg.schedule, undefined, 'pas de fenetre horaire');
});

test('aucune regle ne combine matchUpdateTypes et rangeStrategy (config invalide)', () => {
  for (const r of cfg.packageRules) {
    assert.ok(!(r.matchUpdateTypes && r.rangeStrategy), r.description);
  }
});

test('Polyfin reste en revue manuelle', () => {
  const polyfin = cfg.packageRules.find((r) => r.matchPackageNames?.includes('ghcr.io/moodiness/polyfin'));
  assert.ok(polyfin);
  assert.equal(polyfin.automerge, false);
});

test('composants critiques en PR individuelles, apres les groupes', () => {
  const names = cfg.packageRules.filter((r) => r.description?.startsWith('Composant critique'));
  assert.ok(names.length >= 8);
  const lastGroup = Math.max(...cfg.packageRules.map((r, i) => (r.groupName ? i : -1)));
  for (const r of names) {
    assert.equal(r.groupName, null);
    assert.ok(cfg.packageRules.indexOf(r) > lastGroup);
  }
});

test('factory Optio gelee', () => {
  const freeze = cfg.packageRules.find((r) => r.matchFileNames?.includes('k8s/**/optio/**'));
  assert.equal(freeze.enabled, false);
});

test('Meilisearch reste bloque sur sa mineure (migration manuelle de la base)', () => {
  const meili = cfg.packageRules.find((r) => r.matchPackageNames?.includes('getmeili/meilisearch'));
  assert.ok(meili);
  assert.equal(meili.automerge, false);
  assert.match('v1.46.0', new RegExp(meili.allowedVersions.slice(1, -1)));
  assert.doesNotMatch('v1.57.0', new RegExp(meili.allowedVersions.slice(1, -1)));
});

const rule = (frag) => cfg.packageRules.find((r) => r.description?.includes(frag));
const allowed = (r, v) => new RegExp(r.allowedVersions.slice(1, -1)).test(v);

test('MySQL : seules les LTS 8.4 et 9.7, pas les Innovation', () => {
  const r = rule('MySQL : seules');
  assert.ok(r);
  for (const v of ['8.4.13', '9.7.4']) assert.ok(allowed(r, v), v);
  for (const v of ['26.10.0', '9.5.0', '9.6.0', '8.0.40', '8.3.0']) assert.ok(!allowed(r, v), v);
});

test('Node versions paires, Ubuntu LTS seulement', () => {
  const n = rule('Node : versions paires');
  for (const v of ['26.13.1', 'v24.22.3', '22.23.5']) assert.ok(allowed(n, v), v);
  for (const v of ['27.0.0', 'v25.1.0', '23.3.0']) assert.ok(!allowed(n, v), v);
  const u = rule('Ubuntu : LTS');
  for (const v of ['24.04', '26.04', '26.04-20261101']) assert.ok(allowed(u, v), v);
  for (const v of ['25.10', '26.10', '25.04']) assert.ok(!allowed(u, v), v);
});

test('bases a etat : majeure sur approbation, sans automerge, label et maturite 14 jours', () => {
  const r = rule('majeure sur approbation');
  assert.equal(r.dependencyDashboardApproval, true);
  assert.deepEqual(r.matchUpdateTypes, ['major']);
  assert.ok(r.addLabels.includes('montee-majeure'));
  assert.equal(r.minimumReleaseAge, '14 days');
  for (const n of ['mysql', 'mariadb', 'postgres', 'redis', 'valkey/valkey', 'mongo', 'cloudnative-pg', 'longhorn']) {
    assert.ok(r.matchPackageNames.includes(n), n);
  }
});

test('majeures : separees, sans automerge, checklist dans la PR', () => {
  assert.equal(cfg.separateMajorMinor, true);
  const r = rule("Majeures : jamais d'automerge");
  assert.equal(r.automerge, false);
  assert.match(r.prBodyNotes.join('\n'), /Sauvegarde.*restauration/);
});

test('Job media-layout-v1 : hors perimetre Renovate (template de Job immuable)', () => {
  const freeze = cfg.packageRules.find((r) => r.matchFileNames?.includes(MEDIA_LAYOUT_JOB));
  assert.ok(freeze, `renovate.json doit exclure ${MEDIA_LAYOUT_JOB} des montees Renovate`);
  assert.equal(freeze.enabled, false, 'le fichier du Job media-layout-v1 ne doit plus etre mis a jour');
});

test('Job media-layout-v1 : image figee sur celle du Job vivant, sans digest', async () => {
  const manifest = await readFile(new URL(`../${MEDIA_LAYOUT_JOB}`, import.meta.url), 'utf8');
  const images = [...manifest.matchAll(/^\s*image:\s*(\S+)$/gm)].map((m) => m[1]);
  assert.deepEqual(images, ['busybox:1.36.1'], 'image differente du Job vivant : Argo renverrait ComparisonError');
});

test('Velero : plugin AWS borne a la ligne compatible avec le chart', async () => {
  const r = rule('Velero plugin AWS');
  assert.ok(r);
  assert.deepEqual(r.matchPackageNames, ['velero/velero-plugin-for-aws']);
  assert.ok(allowed(r, 'v1.14.5'));
  assert.ok(!allowed(r, 'v1.15.0'));
  const read = (p) => readFile(new URL(`../k8s/infrastructure/controllers/velero/${p}`, import.meta.url), 'utf8');
  const plugin = (await read('values.yaml')).match(/velero\/velero-plugin-for-aws:(v[\d.]+)/)?.[1];
  assert.ok(allowed(r, plugin), `plugin ${plugin} hors borne Renovate`);
  // Un chart d une autre majeure change la version de Velero : revoir la borne et le plugin ensemble.
  assert.match(await read('kustomization.yaml'), /name: velero\n(?:.*\n){1}\s*version: 12\./);
});
