export function corpusPage(index, size) {
  if (index >= size) throw new RangeError('index exceeds corpus');
  const lang = index % 2 === 0 ? 'fr' : 'en';
  const localIndex = Math.floor(index / 2);
  const id = String(localIndex).padStart(4, '0');
  const phrase = lang === 'fr' ? 'nébuleuse orange' : 'copper meadow';
  const alt = lang === 'fr' ? 'orange loin nébuleuse' : 'meadow beyond copper';
  let text = `${lang.toUpperCase()} archive note ${id}.`;
  if (localIndex < 10) text += ` ${phrase} target ${lang} document ${id}.`;
  else if (localIndex < 20) text += ` ${alt} decoy ${lang} document ${id}.`;
  return { page: `bench/${lang}-${id}.md`, text };
}

export function relevance(items, expected) {
  const normalizePage = page => String(page).replace(/\.md$/, '');
  const pages = [...new Set(items.map(item => normalizePage(item.page)))];
  const expectedPages = new Set([...expected].map(normalizePage));
  const relevant = pages.filter(page => expectedPages.has(page)).length;
  return { hits: pages.length, relevant, precision: pages.length ? relevant / pages.length : 0, recall: relevant / expectedPages.size };
}

// Bounds both the total duration and the size of a download held in memory.
export async function download(url, { timeoutMs, maxBytes }) {
  const response = await fetch(url, { signal: AbortSignal.timeout(timeoutMs) });
  if (!response.ok) throw new Error(`download failed: HTTP ${response.status}`);
  const chunks = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.length;
    if (size > maxBytes) throw new Error(`download exceeds ${maxBytes} bytes`);
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}
