import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
// This contract test imports pure fixtures only; it does not start SilverBullet or require --binary.
import { corpusPage, download, relevance } from '../../scripts/silverbullet-search-fixtures.mjs';

test('fixture corpus contains deterministic bilingual phrase and word-only decoys', () => {
  assert.deepEqual(corpusPage(0, 100),
    { page: 'bench/fr-0000.md', text: 'FR archive note 0000. nébuleuse orange target fr document 0000.' });
  assert.deepEqual(corpusPage(1, 100),
    { page: 'bench/en-0000.md', text: 'EN archive note 0000. copper meadow target en document 0000.' });
  assert.match(corpusPage(20, 100).text, /orange loin nébuleuse/);
  assert.throws(() => corpusPage(100, 100), RangeError);
});

test('relevance counts unique pages and ignores SilverBullet passage duplicates', () => {
  const expected = new Set(['bench/fr-0000.md', 'bench/fr-0001.md']);
  assert.deepEqual(relevance([
    { page: 'bench/fr-0000.md' }, { page: 'bench/fr-0000.md' }, { page: 'bench/fr-0002.md' },
  ], expected), { hits: 2, relevant: 1, precision: 0.5, recall: 0.5 });
});

test('download is bounded in size and in total duration', async () => {
  const server = http.createServer((req, res) => {
    res.write('x'.repeat(100));
    if (req.url !== '/stall') res.end();
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${server.address().port}`;
  try {
    assert.equal((await download(base, { timeoutMs: 5000, maxBytes: 100 })).length, 100);
    await assert.rejects(download(base, { timeoutMs: 5000, maxBytes: 99 }), /exceeds 99 bytes/);
    await assert.rejects(download(`${base}/stall`, { timeoutMs: 200, maxBytes: 1000 }), { name: 'TimeoutError' });
  } finally {
    server.closeAllConnections();
    server.close();
  }
});
