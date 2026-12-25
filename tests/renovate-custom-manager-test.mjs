import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';

const config = JSON.parse(await readFile(new URL('../renovate.json', import.meta.url), 'utf8'));
const yamlManager = config.customManagers.find((manager) => manager.managerFilePatterns.includes('/\\.yaml$/'));
const dockerfileManager = config.customManagers.find((manager) => manager.managerFilePatterns.includes('/Dockerfile$/'));

function extract(manager, text) {
  for (const source of manager.matchStrings) {
    const match = new RegExp(source, 'm').exec(text);
    if (match?.groups) return match.groups;
  }
  return undefined;
}

test('canonical Docker annotation keeps datasource and depName separate', () => {
  const groups = extract(
    yamlManager,
    'image: onerahmet/openai-whisper-asr-webservice:v1.9.1 # renovate: datasource=docker depName=onerahmet/openai-whisper-asr-webservice',
  );
  assert.deepEqual(
    { datasource: groups?.datasource, depName: groups?.depName, currentValue: groups?.currentValue },
    { datasource: 'docker', depName: 'onerahmet/openai-whisper-asr-webservice', currentValue: 'v1.9.1' },
  );
});

test('digest-pinned Docker annotation keeps the release tag discoverable', () => {
  const groups = extract(
    yamlManager,
    'image: ghcr.io/moodiness/polyfin:0.117.2@sha256:7747f5f7695b83162bc1396128f5735d861615f2ddb9fc8aa8beb605efde236b # renovate: datasource=docker depName=ghcr.io/moodiness/polyfin',
  );
  assert.deepEqual(
    { datasource: groups?.datasource, depName: groups?.depName, currentValue: groups?.currentValue },
    { datasource: 'docker', depName: 'ghcr.io/moodiness/polyfin', currentValue: '0.117.2' },
  );
});

test('canonical Helm annotation carries the chart name and registry= (not registryUrl=)', () => {
  const groups = extract(
    yamlManager,
    'cilium_baseline=1.20.5 # renovate: datasource=helm depName=cilium registry=https://helm.cilium.io',
  );
  assert.deepEqual(
    { datasource: groups?.datasource, depName: groups?.depName, currentValue: groups?.currentValue, registryUrl: groups?.registryUrl },
    { datasource: 'helm', depName: 'cilium', currentValue: '1.20.5', registryUrl: 'https://helm.cilium.io' },
  );
});

test('canonical Dockerfile annotation (datasource= depName=) is not read as datasource "datasource"', () => {
  const line = 'ARG MISE_VERSION=2026.11.7 # renovate: datasource=github-releases depName=jdx/mise';
  const groups = extract(dockerfileManager, line);
  assert.deepEqual(
    { datasource: groups?.datasource, depName: groups?.depName, currentValue: groups?.currentValue },
    { datasource: 'github-releases', depName: 'jdx/mise', currentValue: '2026.11.7' },
  );
  for (const source of dockerfileManager.matchStrings) {
    const match = new RegExp(source, 'm').exec(line);
    assert.notEqual(match?.groups?.datasource, 'datasource');
  }
});

test('every renovate annotation in the repo is read by a manager with a known datasource', async () => {
  const { execFileSync } = await import('node:child_process');
  const root = new URL('..', import.meta.url).pathname;
  const files = execFileSync('git', ['-C', root, 'ls-files'], { encoding: 'utf8' }).split('\n').filter(Boolean);
  const managers = config.customManagers.filter((m) => m.managerFilePatterns.some((p) => p.startsWith('/')));
  for (const file of files) {
    if (file === 'renovate.json' || file.startsWith('tests/')) continue;
    const text = await readFile(new URL(`../${file}`, import.meta.url), 'utf8').catch(() => '');
    for (const line of text.split('\n')) {
      if (!/#\s?renovate:/.test(line)) continue;
      const applicable = managers.filter((m) => m.managerFilePatterns.some((p) => new RegExp(p.slice(1, -1)).test(file)));
      for (const manager of applicable) {
        for (const source of manager.matchStrings) {
          const g = new RegExp(source, 'm').exec(line)?.groups;
          if (!g?.datasource) continue;
          assert.notEqual(g.datasource, 'datasource', `${file}: ${line}`);
          assert.ok(['docker', 'helm', 'github-releases', 'github-tags'].includes(g.datasource), `${file}: ${line}`);
          assert.ok(!/\s/.test(g.depName ?? ''), `${file}: ${line}`);
        }
      }
    }
  }
});

test('legacy docker= annotation remains supported', () => {
  const groups = extract(
    yamlManager,
    'name: "ghcr.io/zapier/kubechecks:v0.3.0" # renovate: docker=ghcr.io/zapier/kubechecks',
  );
  assert.deepEqual(
    { datasource: groups?.datasource, depName: groups?.depName, currentValue: groups?.currentValue },
    { datasource: 'docker', depName: 'ghcr.io/zapier/kubechecks', currentValue: 'v0.3.0' },
  );
});

test('legacy Dockerfile github-releases annotation remains supported', () => {
  const groups = extract(
    dockerfileManager,
    'ARG IMAGE_VERSION=3.5.0 # renovate: github-releases=assafelovic/gpt-researcher',
  );
  assert.deepEqual(
    { datasource: groups?.datasource, depName: groups?.depName, currentValue: groups?.currentValue },
    { datasource: 'github-releases', depName: 'assafelovic/gpt-researcher', currentValue: '3.5.0' },
  );
});

test('canonical annotations never regress to datasource=datasource', () => {
  for (const text of [
    'image: example/image:v1.2.3 # renovate: datasource=docker depName=example/image',
    'version: 1.2.3 # renovate: datasource=helm depName=example/chart',
  ]) {
    const groups = extract(yamlManager, text);
    assert.notEqual(groups?.datasource, 'datasource');
  }
});

test('the Authentik pin of the V1 contract follows the chart bump', async () => {
  const shellManager = config.customManagers.find((manager) => manager.managerFilePatterns.includes('/\\.sh$/'));
  const script = await readFile(new URL('../scripts/check-v1-active-contract.sh', import.meta.url), 'utf8');
  const line = script.split('\n').find((candidate) => candidate.startsWith('authentik_version='));
  const groups = extract(shellManager, line);
  const chart = await readFile(new URL('../k8s/infrastructure/auth/authentik/kustomization.yaml', import.meta.url), 'utf8');
  assert.deepEqual(
    { datasource: groups?.datasource, depName: groups?.depName, registryUrl: groups?.registryUrl },
    { datasource: 'helm', depName: 'authentik', registryUrl: 'https://charts.goauthentik.io' },
  );
  assert.ok(chart.includes(`version: ${groups.currentValue}`));
});

// PLT-1110 : La Suite et Collabora. Chaque motif est joué sur les fichiers en place.
const lasuiteManagers = config.customManagers.filter((m) => m.description?.startsWith('La Suite'));
const readRepo = (file) => readFile(new URL(`../${file}`, import.meta.url), 'utf8');
const captures = (text, file) => lasuiteManagers
  .filter((m) => m.managerFilePatterns.some((p) => new RegExp(p.slice(1, -1)).test(file)))
  .flatMap((m) => m.matchStrings.flatMap((source) => [...text.matchAll(new RegExp(source, 'g'))]
    .map((match) => `${m.datasourceTemplate} ${match.groups.depName} ${match.groups.currentValue}`)));

test('La Suite : les charts et les images en place sont tous captures', async () => {
  const apps = 'k8s/optional/lasuite/apps.yaml';
  const office = 'k8s/optional/lasuite/office-app.yaml';
  const text = await readRepo(apps);
  const officeText = await readRepo(office);
  const found = [...captures(text, apps), ...captures(officeText, office)];
  // Autant de captures que de cartes {repository, tag} et de charts Git : aucune image oubliee.
  const maps = [...`${text}\n${officeText}`.matchAll(/\brepository:/g)].length;
  const charts = [...text.matchAll(/^\s+targetRevision:/gm)].length;
  assert.equal(found.length, maps + charts, found.join('\n'));
  assert.deepEqual(found.map((f) => f.split(' ').slice(0, 2).join(' ')).sort(), [
    'docker docker.io/collabora/code',
    'docker ghcr.io/docspec/api',
    'docker lasuite/drive-backend',
    'docker lasuite/drive-frontend',
    'docker lasuite/impress-backend',
    'docker lasuite/impress-frontend',
    'docker lasuite/impress-y-provider',
    'docker lasuite/impress-yhub',
    'github-releases suitenumerique/docs',
    'github-releases suitenumerique/drive',
  ]);
  // Collabora : chart Helm lu par le gestionnaire argocd, limite a ce fichier.
  assert.deepEqual(config.argocd.managerFilePatterns, ['/^k8s/optional/lasuite/office-app\\.yaml$/']);
});

test('La Suite : les motifs ignorent les autres depots, les autres fichiers et les autres cartes', () => {
  const apps = 'k8s/optional/lasuite/apps.yaml';
  const chart = 'repoURL: https://github.com/suitenumerique/docs.git\n    targetRevision: v6.0.4\n';
  const image = 'image: {repository: lasuite/impress-backend, tag: v6.0.4}';
  assert.equal(captures(chart, apps).length, 1);
  assert.equal(captures(image, apps).length, 1);
  assert.deepEqual(captures(chart.replace('suitenumerique/docs', 'example/docs'), apps), []);
  assert.deepEqual(captures(chart.replace('v6.0.4', 'main'), apps), []);
  assert.deepEqual(captures('resources: {requests: {cpu: 10m, memory: 128Mi}}', apps), []);
  assert.deepEqual(captures(`${chart}${image}`, 'k8s/applications/platform/x/values.yaml'), []);
});
