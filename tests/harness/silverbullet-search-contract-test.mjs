import test from 'node:test';
import assert from 'node:assert/strict';
// This contract test imports pure fixtures only; it does not start SilverBullet or require --binary.
import { corpusPage, relevance } from '../../scripts/silverbullet-search-fixtures.mjs';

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
