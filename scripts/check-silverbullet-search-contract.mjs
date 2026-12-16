#!/usr/bin/env node
// Download the pinned upstream server, then run the fixture unit tests and the local HTTP benchmark.
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { download } from './silverbullet-search-fixtures.mjs';

const assets = {
  'darwin-arm64': ['silverbullet-server-darwin-aarch64.zip', 'd89f24792bf7232e46d883a3a781561624d3fb3b67eb5c4c228b6d37db5cee65'],
  'darwin-x64': ['silverbullet-server-darwin-x86_64.zip', 'b83e1e46c6a8370c4be58da9560b10e912c77ad699f38b91ff4f8d2834be1141'],
  'linux-arm64': ['silverbullet-server-linux-aarch64.zip', 'c5bc246e8e6fb1b1c6f68cd335d68b4752cafda10368d011eb61d83627f57380'],
  'linux-x64': ['silverbullet-server-linux-x86_64.zip', 'daf4455383dbb90176c0abc7d70095b15dc88e71cf411cd29f0bcc56a7f08f14'],
};
const asset = assets[`${process.platform}-${process.arch}`];
if (!asset) throw new Error(`SilverBullet 3.0.1 server binary is not pinned for ${process.platform}-${process.arch}`);

const work = await mkdtemp(path.join(tmpdir(), 'plt805-silverbullet-check-'));
try {
  const [name, expectedSha256] = asset;
  // The pinned archives are about 20 MB.
  const archive = await download(`https://github.com/silverbulletmd/silverbullet/releases/download/3.0.1/${name}`,
    { timeoutMs: 120_000, maxBytes: 64 * 1024 * 1024 });
  const sha256 = createHash('sha256').update(archive).digest('hex');
  if (sha256 !== expectedSha256) throw new Error(`SilverBullet archive SHA-256 mismatch: ${sha256}`);
  const archivePath = path.join(work, name);
  const binaryDir = path.join(work, 'bin');
  await writeFile(archivePath, archive);
  execFileSync('unzip', ['-q', archivePath, '-d', binaryDir], { timeout: 60_000 });
  const binary = path.join(binaryDir, 'silverbullet');
  execFileSync(process.execPath, ['--test', 'tests/harness/silverbullet-search-contract-test.mjs'], { stdio: 'inherit', timeout: 60_000 });
  execFileSync(process.execPath, ['scripts/silverbullet-search-bench.mjs', '--binary', binary], { stdio: 'inherit', timeout: 600_000 });
} finally {
  await rm(work, { recursive: true, force: true });
}
