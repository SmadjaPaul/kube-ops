# Second brain : mesure de recherche native et qualification QMD (PLT-811)

2026-12-08 · ticket PLT-811 · preuve STATIC (mesure locale, corpus fictif)

## Décision

**Rien n'est activé (`not_enabled`, fail-closed).** QMD n'a pas été mesuré ici (`qmd` absent du pod) : le banc ne
constate aucun gain et ne conclut pas sur QMD ; la recherche native suffit à la recherche lexicale FR/EN (nDCG@10 = 1,00).

## Corpus et méthode

- Corpus fictif déterministe (graine 811) : 10 sujets × 5 sous-sujets, FR/EN alternés, 138 termes.
- 40 requêtes : 20 lexicales (sous-sujet cité sans accent) + 20 paraphrases (aucun mot partagé) ; pertinence exigée : même sujet, même langue, même sous-sujet, l'autre langue est un distracteur.
- Index inversé en mémoire (titre ×3, tags ×2, corps ×1) : « All words », accents pliés, pluriels ; latence p50/p95 sur 40 requêtes ; RSS pic via `process.resourceUsage().maxRSS`.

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

Valeurs d'une exécution (Node 26.14.0, 2026-12-08) : la latence varie d'une exécution à l'autre (p95 observé entre 0,05 et 0,32 ms selon la machine et la charge), la pertinence et les digests sont stables.

## Seuils et garde-fous

- QMD n'est activé que si gain nDCG ≥ 0,05, latence p95 ≤ 2× native et ≤ 250 ms, RAM pic ≤ 1,5× native.
- Index local par tenant, reconstructible (graine + digest) ; aucun MCP public ; aucun corpus sensible.
- Refus fail-closed : corpus sensible → exception ; QMD non mesuré → `not_enabled`, jamais `PASS` ; pic RSS de QMD non mesuré → seuil RAM non tenu ; valeurs injectées dans la commande QMD (`{corpus}`, `{tenant}`, `{work}`, `{query}`) → quotées, un mot du corpus n'est jamais interprété par le shell ; `tenant` hors motif → refus `invalid_tenant`, l'écriture reste dans `--work-dir`.

## Reproduction

```bash
node scripts/second-brain-search-bench.mjs --corpus-size {100,1000} --work-dir /tmp/bench && node --test tests/harness/second-brain-search-bench-test.mjs
```

Avec `qmd` installé, le banc mesure QMD via `--qmd-setup 'qmd init && qmd collection add {corpus} --name {tenant} && qmd update && qmd embed' --qmd-command 'qmd search {query}'`.

## Limites et suite

- Preuve STATIC sur corpus fictif : elle ne remplace pas une mesure sur le second brain réel.
- QMD non mesuré dans ce pod (`qmd` absent, non installé) : rien n'est activé faute de gain constaté, pas sur une comparaison chiffrée QMD contre native ; l'écart restant (paraphrase, inter-langue) n'est pas comblé.
- Réouvrir la décision si le mode sémantique natif ne suffit pas, ou si un index local réduit la latence.
