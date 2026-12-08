import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { checkNodeToolchain } from '../../scripts/check-node-toolchain.mjs';

const version = '26.13.1';

function fixture() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'node-toolchain-contract-'));
  fs.mkdirSync(path.join(root, 'website'), { recursive: true });
  fs.mkdirSync(path.join(root, '.github/workflows'), { recursive: true });
  fs.writeFileSync(path.join(root, '.nvmrc'), `${version}\n`);
  fs.writeFileSync(path.join(root, 'mise.toml'), `[tools]\nnode = "${version}"\n`);
  fs.writeFileSync(path.join(root, 'mise.lock'), `[[tools.node]]\nversion = "${version}"\n`);
  for (const file of ['package.json', 'website/package.json']) {
    fs.writeFileSync(path.join(root, file), JSON.stringify({ engines: { node: `v${version}` } }));
  }
  fs.writeFileSync(
    path.join(root, '.github/workflows/node.yml'),
    'steps:\n  - uses: actions/setup-node@sha\n    with:\n      node-version-file: .nvmrc\n',
  );
  fs.writeFileSync(
    path.join(root, '.github/workflows/mise.yml'),
    'run: |\n  expected_node="$(cat ../../.nvmrc)"\n  selected_node="$(mise exec -- node --version)"\n  test "$selected_node" = "v$expected_node"\n',
  );
  return root;
}

test('all repository declarations and installed Node agree', () => {
  const root = fixture();
  try {
    assert.deepEqual(checkNodeToolchain(root, `v${version}`), []);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

for (const [file, contents, expected] of [
  ['.nvmrc', '26.14.0\n', 'mise.toml'],
  ['mise.toml', '[tools]\nnode = "26.14.0"\n', 'mise.toml'],
  ['mise.lock', '[[tools.node]]\nversion = "26.14.0"\n', 'mise.lock'],
  ['package.json', JSON.stringify({ engines: { node: 'v26.14.0' } }), 'package.json'],
  ['website/package.json', JSON.stringify({ engines: { node: 'v26.14.0' } }), 'website/package.json'],
  [null, null, 'installed Node'],
  [null, null, 'node-version=26.14.0'],
  [null, null, 'both node-version and node-version-file'],
  [null, null, 'mise Node runtime must be compared with the repository .nvmrc'],
  [null, null, 'no checked Node version'],
]) {
  test(`fails closed when ${expected} disagrees or is absent`, () => {
    const root = fixture();
    try {
      if (file) fs.writeFileSync(path.join(root, file), contents);
      if (expected === 'installed Node') {
        assert.match(checkNodeToolchain(root, 'v26.14.0').join('\n'), /installed Node/);
      } else if (expected === 'node-version=26.14.0') {
        fs.writeFileSync(
          path.join(root, '.github/workflows/node.yml'),
          'steps:\n  - uses: actions/setup-node@sha\n    with:\n      node-version: 26.14.0\n',
        );
        assert.match(checkNodeToolchain(root, `v${version}`).join('\n'), /node-version=26\.14\.0/);
      } else if (expected === 'both node-version and node-version-file') {
        fs.writeFileSync(
          path.join(root, '.github/workflows/node.yml'),
          'steps:\n  - uses: actions/setup-node@sha\n    with:\n      node-version: 26.13.1\n      node-version-file: .nvmrc\n',
        );
        assert.ok(checkNodeToolchain(root, `v${version}`).join('\n').includes(expected));
      } else if (expected === 'no checked Node version') {
        fs.writeFileSync(path.join(root, '.github/workflows/node.yml'), 'steps:\n  - uses: actions/setup-node@sha\n');
        assert.match(checkNodeToolchain(root, `v${version}`).join('\n'), /no checked Node version/);
      } else if (expected === 'mise Node runtime must be compared with the repository .nvmrc') {
        fs.writeFileSync(
          path.join(root, '.github/workflows/mise.yml'),
          'run: |\n  selected_node="$(mise exec -- node --version)"\n',
        );
        assert.ok(checkNodeToolchain(root, `v${version}`).join('\n').includes(expected));
      } else {
        assert.ok(checkNodeToolchain(root, `v${version}`).join('\n').includes(expected));
      }
    } finally {
      fs.rmSync(root, { recursive: true, force: true });
    }
  });
}
