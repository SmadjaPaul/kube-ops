# Second brain : mesure de recherche native et qualification QMD (PLT-811)

2026-12-08 · ticket PLT-811 · preuve STATIC (mesure locale, corpus fictif)

## Décision

**QMD écarté (`not_enabled`).** La recherche native suffit pour la recherche lexicale FR/EN : nDCG@10
et rappel@10 valent 1,00 sur les 20 requêtes lexicales, à 100 comme à 1000 notes, en p95 ≤ 0,2 ms et
≤ 77 Mio de RSS pic. Aucun gain n'est démontré, donc aucun index supplémentaire n'est activé ; l'écart
restant (paraphrase, inter-langue) relève du mode sémantique natif.

## Corpus et méthode

- Corpus fictif déterministe (graine 811) : 10 sujets × 5 sous-sujets, FR/EN alternés, 138 termes.
- 40 requêtes : 20 lexicales (sous-sujet cité sans accent) + 20 paraphrases (aucun mot partagé).
- Pertinence exigée : même sujet, même langue, même sous-sujet ; l'autre langue est un distracteur.
- Index inversé en mémoire (titre ×3, tags ×2, corps ×1) : « All words », accents pliés, pluriels ;
  latence p50/p95 sur 40 requêtes ; RSS pic via `process.resourceUsage().maxRSS`.

## Mesures

| Mesure | 100 notes | 1000 notes |
|---|---|---|
| Digest corpus | `273ae7e9…de30f` | `0eab5e73…5e65f9` |
| Rappel@10 / nDCG@10 / MRR (lexical) | 1,00 / 1,00 / 1,00 | 1,00 / 1,00 / 1,00 |
| Rappel inter-langue (lexical) | 0,00 | 0,00 |
| nDCG@10 (paraphrase) | 0,00 | 0,00 |
| Latence p50 / p95 | 0,022 / 0,047 ms | 0,042 / 0,148 ms |
| RAM base / pic | 55,1 / 63,6 Mio | 64,4 / 76,3 Mio |
| Construction index | 4,7 ms | 33,5 ms |

Valeurs d'une exécution (Node 26.14.0, 2026-12-08) : la latence varie d'une exécution à l'autre (p95
observé entre 0,05 et 0,21 ms), la pertinence et les digests sont stables.

## Seuils et garde-fous

- QMD n'est activé que si gain nDCG ≥ 0,05, latence p95 ≤ 2× native, RAM pic ≤ 1,5× native (p95 ≤ 250 ms).
- Index local par tenant, reconstructible (graine + digest) ; aucun MCP public ; aucun corpus sensible.
- Refus fail-closed : corpus sensible → exception ; QMD non mesuré → `not_enabled`, jamais `PASS`.
- Valeurs injectées dans la commande QMD (`{corpus}`, `{tenant}`, `{work}`, `{query}`) : quotées, un mot du
  corpus n'est jamais interprété par le shell.
- Seuil RAM : un pic RSS de QMD non mesuré ne vaut pas seuil tenu, QMD reste écarté.

## Reproduction

```bash
node scripts/second-brain-search-bench.mjs --corpus-size 100 --work-dir /tmp/bench
node scripts/second-brain-search-bench.mjs --corpus-size 1000 --work-dir /tmp/bench
node --test tests/harness/second-brain-search-bench-test.mjs
```

Avec `qmd` installé, le banc mesure QMD via `--qmd-setup 'qmd init && qmd collection add {corpus} --name {tenant} && qmd update && qmd embed' --qmd-command 'qmd search {query}'`.

## Limites et suite

- Preuve STATIC sur corpus fictif : elle ne remplace pas une mesure sur le second brain réel.
- QMD non mesuré dans ce pod (`qmd` absent, non installé) : la décision « écarté » repose sur l'absence
  de gain démontré, pas sur une comparaison chiffrée QMD contre native.
- Réouvrir la décision si le mode sémantique natif ne suffit pas, ou si un index local réduit la latence.
