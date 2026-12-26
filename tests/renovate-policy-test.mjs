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
  // D-2026-12-14-04 : 0.127.0 et plus relaient la video par le pod, pas de montee sans revue.
  const borne = cfg.packageRules.find((r) => r.allowedVersions && r.matchPackageNames?.includes('ghcr.io/moodiness/polyfin'));
  const admise = new RegExp(borne.allowedVersions.slice(1, -1));
  for (const v of ['0.126.0', '0.126.1']) assert.match(v, admise);
  for (const v of ['0.127.0', '0.137.0', '0.200.0', '1.0.0']) assert.doesNotMatch(v, admise);
});

test('ghcr.io et quay.io : lots etales, sans automerge, le reste visible en attente', () => {
  const noDate = /^(ghcr|quay)\.io\//;
  const optional = cfg.packageRules.filter((r) => r.minimumReleaseAgeBehaviour === 'timestamp-optional');
  assert.equal(cfg.minimumReleaseAgeBehaviour, undefined, 'jamais en reglage general');
  assert.ok(optional.length >= 13);
  const nights = new Map();
  for (const r of optional) {
    for (const name of r.matchPackageNames) assert.match(name.replace(/[\\/^]/g, (c) => (c === '/' ? '/' : '')).replace(/^\//, ''), noDate);
    assert.ok(!r.matchUpdateTypes?.includes('major') && !r.matchUpdateTypes?.includes('digest'), r.description);
    assert.notEqual(r.automerge, true);
    if (!r.description.startsWith('Lot étalé')) continue;
    assert.equal(r.updateNotScheduled, false);
    assert.match(r.prBodyNotes.join(), /au moins 3 jours/);
    nights.set(r.schedule[0], (nights.get(r.schedule[0]) ?? 0) + 1);
  }
  for (const [night, count] of nights) assert.ok(count <= 2, night);
  // Etat ou effet sur le DNS du LAN : un lot chacun.
  for (const name of ['ghcr.io/viren070/aiostreams', 'ghcr.io/home-operations/external-dns-unifi-webhook']) {
    const lots = optional.filter((r) => r.description.startsWith('Lot étalé') && r.matchPackageNames.includes(name));
    assert.deepEqual(lots.map((r) => r.matchPackageNames), [[name]]);
  }
  const waiting = cfg.packageRules.filter((r) => /ghcr et quay à examiner$/.test(r.groupName ?? ''));
  assert.equal(waiting.length, 2);
  for (const r of waiting) assert.equal(r.minimumReleaseAgeBehaviour, undefined);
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

// PLT-127 : la Factory n est plus gelee (Optio moteur depuis D-2026-11-25-05) ; ses dependances
// upstream arrivent en un lot hebdomadaire sans automerge, jamais par digest de latest.
test('Factory : Optio et Agentgateway en lot hebdomadaire, sans automerge', () => {
  assert.ok(!cfg.packageRules.some((r) => r.matchFileNames?.includes('k8s/**/optio/**')), 'ancien gel Optio');
  const r = cfg.packageRules.find((x) => x.groupName === 'Factory Optio et Agentgateway');
  assert.ok(r);
  assert.equal(r.automerge, false);
  assert.deepEqual(r.schedule, ['before 6am on monday']);
  const re = r.matchPackageNames.filter((p) => p.startsWith('/')).map((p) => new RegExp(p.slice(1, -1)));
  for (const n of ['ghcr.io/jonwiggins/optio-api', 'ghcr.io/jonwiggins/optio-web', 'ghcr.io/jonwiggins/optio-agent-base', 'ghcr.io/jonwiggins/optio']) {
    assert.ok(re.some((x) => x.test(n)), n);
  }
  assert.ok(r.matchPackageNames.includes('cr.agentgateway.dev/agentgateway'));
  // apres les autres groupes (il les surcharge), avant les regles majeures et critiques
  const i = cfg.packageRules.indexOf(r);
  assert.ok(i > cfg.packageRules.findIndex((x) => x.groupName === 'Images conteneurs'));
  assert.ok(i < cfg.packageRules.findIndex((x) => x.description?.startsWith('Majeures : PR individuelles')));
});

test('Factory : optio-agent-base sans digest, images internes hors Renovate', () => {
  const base = cfg.packageRules.find((r) => r.matchPackageNames?.includes('ghcr.io/jonwiggins/optio-agent-base'));
  assert.ok(base.matchPackageNames.includes('ghcr.io/jonwiggins/optio'), 'chart OCI sans digest');
  assert.equal(base.pinDigests, false);
  const pi = cfg.packageRules.find((r) => r.matchPackageNames?.includes('ghcr.io/smadjapaul/factory-optio-pi'));
  assert.equal(pi.enabled, false);
});

test('Agentgateway epingle par tag et digest (un digest seul suit latest)', async () => {
  const m = await readFile(new URL('../k8s/applications/platform/agentgateway/resources.yaml', import.meta.url), 'utf8');
  const images = [...m.matchAll(/image:\s*(cr\.agentgateway\.dev\/agentgateway\S*)/g)].map((x) => x[1]);
  assert.ok(images.length > 0);
  for (const i of images) assert.match(i, /^cr\.agentgateway\.dev\/agentgateway:v\d+\.\d+\.\d+@sha256:[a-f0-9]{64}$/);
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

test('Fleet : MySQL borne a 8.4, apres la regle LTS qu elle restreint', () => {
  const r = cfg.packageRules.find((x) => x.matchFileNames?.includes('k8s/optional/fleet/mysql.yaml'));
  assert.ok(r);
  const re = new RegExp(r.allowedVersions.slice(1, -1));
  assert.ok(re.test('8.4.14'));
  assert.ok(!re.test('9.7.4'));
  assert.ok(cfg.packageRules.indexOf(r) > cfg.packageRules.findIndex((x) => x.description?.startsWith('MySQL : seules')));
});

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

test('Velero : core borne a la ligne 1.18.x, sans digest (barriere du drill HA)', async () => {
  const r = rule('Velero core');
  assert.ok(r, 'renovate.json doit borner le core Velero');
  assert.ok(r.matchPackageNames.includes('docker.io/velero/velero'));
  assert.ok(allowed(r, 'v1.18.5'));
  assert.ok(!allowed(r, 'v1.19.0'), 'le core ne doit pas passer en 1.19 tant que le plugin est en 1.14.x');
  // Pas de digest : la barriere d'admission du drill Home Assistant n'admet que
  // docker.io/velero/velero:vX.Y.Z pour l'init container restore-wait.
  assert.equal(r.pinDigests, false);
  const values = await readFile(new URL('../k8s/infrastructure/controllers/velero/values.yaml', import.meta.url), 'utf8');
  const tag = values.match(/^\s*tag:\s*(v[\d.]+)$/m)?.[1];
  assert.ok(allowed(r, tag), `core ${tag} hors borne Renovate`);
  assert.doesNotMatch(values, /^\s*digest:\s*sha256:/m, 'le core Velero ne doit pas etre epingle par digest');
});

// PLT-929 : la version d un outil de la chaine monte d un bloc (pin du depot, copie
// de l image runner ARC, hook pre-commit). Separe, le depot et l image divergent
// (v1-contract) et le hook diverge du pin du depot (factory-review) : la PR attend
// alors une seconde PR qui n arrive pas.
test('chaine d outils : vale et yq montent d un bloc', () => {
  const vale = cfg.packageRules.find((r) => r.groupName === 'Outils de la chaine : vale');
  assert.ok(vale, 'renovate.json doit regrouper vale (pin du depot, image runner ARC, hook pre-commit)');
  assert.deepEqual(vale.matchManagers, ['mise', 'pre-commit']);
  assert.deepEqual(vale.matchPackageNames, ['vale', 'errata-ai/vale']);
  const yq = cfg.packageRules.find((r) => r.groupName === 'Outils de la chaine : yq');
  assert.ok(yq, 'renovate.json doit regrouper yq (pin du depot, image runner ARC)');
  assert.deepEqual(yq.matchManagers, ['mise']);
  assert.deepEqual(yq.matchPackageNames, ['yq']);
  // Le lot hebdomadaire de l image runner ARC ne capte plus ces deux outils : ils
  // suivent le pin du depot dans la meme PR, sans attendre le lot du lundi.
  const arc = cfg.packageRules.find((r) => r.groupName === 'outils de l\'image runner ARC');
  assert.ok(arc);
  // Les montees majeures restent en PR individuelles : la regle Majeures passe apres ces lots.
  const majeurs = cfg.packageRules.findIndex((r) => r.description?.startsWith('Majeures : PR individuelles'));
  assert.ok(majeurs > 0);
  assert.ok(cfg.packageRules.indexOf(vale) < majeurs);
  assert.ok(cfg.packageRules.indexOf(yq) < majeurs);
});

// PLT-1036 : un outil epingle par le depot et par l image ne passe pas par le lot de
// l image, sinon sa PR ne monte que le depot et v1-contract reste rouge.
test('chaine d outils : un outil commun monte dans la meme PR pour le depot et l image', async () => {
  const tools = async (file) => {
    const text = await readFile(new URL(`../${file}`, import.meta.url), 'utf8');
    const section = text.split(/^\[tools\]$/m)[1].split(/^\[/m)[0];
    return [...section.matchAll(/^"?([\w:-]+)"?\s*=/gm)].map((m) => m[1]);
  };
  const image = await tools('images/arc-ci-runner/mise.toml');
  const common = (await tools('mise.toml')).filter((t) => image.includes(t));
  assert.ok(common.includes('prek') && common.includes('node'), common.join());
  const arc = cfg.packageRules.find((r) => r.groupName === 'outils de l\'image runner ARC');
  // node reste dans le lot : la ligne 24 n existe que dans l image.
  assert.deepEqual(
    [...arc.matchPackageNames].sort(),
    common.filter((t) => t !== 'node').map((t) => `!${t}`).sort(),
  );
  const node = cfg.packageRules.find((r) => r.matchPackageNames?.includes('node') && r.dependencyDashboardApproval);
  assert.ok(node);
  assert.deepEqual(node.matchFileNames, ['mise.toml', '.nvmrc', 'package.json']);
});

test('BookOrbit et SparkyFitness : PR proposee sans attente cachee, avec checklist', () => {
  const rule = (name) => cfg.packageRules.find((r) => r.matchPackageNames?.includes(name));
  const bookorbit = rule('ghcr.io/bookorbit/bookorbit');
  // ghcr.io ne donne pas de date : sans ce reglage, la mise a jour attend sans fin.
  assert.equal(bookorbit.minimumReleaseAgeBehaviour, 'timestamp-optional');
  assert.equal(bookorbit.groupName, null);
  const sparky = rule('codewithcj/sparkyfitness_server');
  assert.equal(sparky.groupName, 'SparkyFitness');
  for (const r of [bookorbit, sparky]) {
    assert.deepEqual(r.schedule, ['at any time']);
    assert.notEqual(r.enabled, false);
    assert.ok(!r.dependencyDashboardApproval);
    assert.match(r.prBodyNotes.join('\n'), /Node[^]*Migrations[^]*Sauvegarde/);
  }
  assert.match(bookorbit.prBodyNotes.join(), /au moins 3 jours/);
  assert.match(sparky.prBodyNotes.join(), /quatre versions/);
});

test('SparkyFitness : le chart et les trois images sont lus par les gestionnaires regex', async () => {
  const file = 'k8s/bootstrap/argocd-root/personal-sparkyfitness-application.yaml';
  const text = await readFile(new URL(`../${file}`, import.meta.url), 'utf8');
  const found = new Set();
  for (const m of cfg.customManagers) {
    if (!m.managerFilePatterns.some((p) => new RegExp(p.slice(1, -1)).test(file))) continue;
    for (const s of m.matchStrings) {
      for (const hit of text.matchAll(new RegExp(s, 'g'))) found.add(hit.groups.depName);
    }
  }
  const images = text.match(/^\s+digest: sha256:/gm).length;
  assert.equal(images, 3);
  assert.deepEqual([...found].sort(), [
    'CodeWithCJ/SparkyFitness',
    'codewithcj/sparkyfitness',
    'codewithcj/sparkyfitness_garmin',
    'codewithcj/sparkyfitness_server',
  ]);
});

test('Matrix : toute montee du chart, minor ou major, rappelle d aligner images:', () => {
  for (const type of ['minor', 'major']) {
    // prBodyNotes est cumulable chez Renovate : les notes de toutes les regles qui visent le paquet s additionnent.
    const notes = cfg.packageRules
      .filter((r) => r.matchPackageNames?.includes('ghcr.io/element-hq/ess-helm/matrix-stack'))
      .filter((r) => !r.matchUpdateTypes || r.matchUpdateTypes.includes(type))
      .flatMap((r) => r.prBodyNotes ?? []);
    assert.match(notes.join('\n'), /Tags du bloc `images:`.*digests/, type);
  }
});

// PLT-1110 : l'amont de La Suite interdit de sauter une version mineure ou majeure.
test('La Suite : chart et images ensemble, une mineure a la fois, sans automerge', async () => {
  const apps = await readFile(new URL('../k8s/optional/lasuite/apps.yaml', import.meta.url), 'utf8');
  const majeures = cfg.packageRules.findIndex((r) => r.description?.startsWith('Majeures : PR individuelles'));
  for (const name of ['docs', 'drive']) {
    const rule = cfg.packageRules.find((r) => r.groupName === `lasuite-${name}`);
    assert.ok(cfg.packageRules.indexOf(rule) > majeures, 'une majeure reste groupee');
    assert.equal(rule.automerge, false);
    assert.equal(rule.minimumReleaseAge, undefined, 'delai general de 3 jours');
    assert.equal(rule.minimumReleaseAgeBehaviour, undefined, 'delai general de 3 jours');
    const images = name === 'docs' ? 'lasuite/impress-' : 'lasuite/drive-';
    assert.ok(rule.matchPackageNames.includes(`suitenumerique/${name}`));
    // Chart et images de l'Application : une seule version.
    const chart = new RegExp(`suitenumerique/${name}\\.git\\s+targetRevision: (\\S+)`).exec(apps)[1];
    const tags = [...apps.matchAll(new RegExp(`repository: (${images}[\\w-]+), tag: ([\\w.-]+)`, 'g'))];
    assert.deepEqual(tags.map((t) => t[1]).sort(), rule.matchPackageNames.slice(1).sort());
    for (const t of tags) assert.equal(t[2], chart, t[1]);
    const approval = cfg.packageRules.find((r) => r.matchUpdateTypes?.includes('major') && r.dependencyDashboardApproval
      && r.matchPackageNames?.includes(`suitenumerique/${name}`));
    assert.deepEqual(approval?.matchPackageNames, rule.matchPackageNames);
    // La borne est un gabarit Renovate : on le joue pour une version en place 6.0.4.
    const source = rule.allowedVersions.slice(1, -1)
      .replaceAll('{{major}}', '6').replaceAll('{{minor}}', '0')
      .replaceAll('{{add minor 1}}', '1').replaceAll('{{add major 1}}', '7');
    const allowed = new RegExp(source);
    for (const v of ['v6.0.5', 'v6.1.1', 'v7.0.2']) assert.match(v, allowed);
    for (const v of ['v6.2.0', 'v6.10.0', 'v7.1.0', 'v8.0.0']) assert.doesNotMatch(v, allowed);
  }
});
