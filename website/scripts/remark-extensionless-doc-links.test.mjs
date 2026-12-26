import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {dirname, join} from 'node:path';
import test from 'node:test';
import {fileURLToPath} from 'node:url';

const SITE = join(dirname(fileURLToPath(import.meta.url)), '..');

// Runs the command of `lint:links` in a synthetic site folder.
const command = JSON.parse(readFileSync(join(SITE, 'package.json'), 'utf8')).scripts['lint:links'].split(' ');

function lintLinks(link) {
  const root = mkdtempSync(join(tmpdir(), 'doc-links-'));
  try {
    for (const name of ['node_modules', 'scripts']) symlinkSync(join(SITE, name), join(root, name));
    mkdirSync(join(root, 'docs'));
    writeFileSync(join(root, 'docs/target.md'), '# Target\n\n## Known heading\n');
    writeFileSync(join(root, 'docs/page.md'), `# Page\n\n[link](${link})\n`);
    const result = spawnSync(join(SITE, 'node_modules/.bin', command[0]), command.slice(1), {cwd: root, encoding: 'utf8'});
    return {status: result.status, output: result.stdout + result.stderr};
  } finally {
    rmSync(root, {recursive: true, force: true});
  }
}

for (const link of ['./target.md', 'target', 'target#known-heading', '#page', 'https://example.org/x']) {
  test(`accepts ${link}`, () => {
    const {status, output} = lintLinks(link);
    assert.equal(status, 0, output);
  });
}

for (const [link, reason] of [
  ['./absent.md', /Cannot find file/],
  ['absent', /Cannot find file/],
  ['target#absent', /Cannot find heading/],
  ['#absent', /Cannot find heading/],
  ['/docs/target', /must be relative/],
]) {
  test(`rejects ${link}`, () => {
    const {status, output} = lintLinks(link);
    assert.notEqual(status, 0);
    assert.match(output, reason);
  });
}
