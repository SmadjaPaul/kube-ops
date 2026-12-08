# Brouillon de CV personnalisé — PRD-180

Parcours « offre retenue → CV spécifique » : le profil maître est la seule source de vérité, l'utilisatrice garde la main sur le document. Aucun service d'agent dédié, aucun appel réseau, aucune donnée transmise à un modèle.

Entrée : profil maître et offres (schéma de `workflow/fixtures.json`, PRD-176). Sorties hors Git : `private/drafts/<offre>/draft.json` (avec écarts et révision), `private/exports/<offre>.<empreinte>.txt`.

## Étapes

```sh
node tests/fixtures/reactive-resume/cv/generate-cv.mjs generate --input <fichier> --offer <offre>
node tests/fixtures/reactive-resume/cv/generate-cv.mjs export --offer <offre>
node --test tests/fixtures/reactive-resume/cv/generate-cv.test.mjs
```

1. `generate` duplique le profil maître, sélectionne les faits et projets en correspondance avec l'offre, signale les écarts, écrit le brouillon et renvoie son lien d'édition (`file://`). L'ordre du profil maître est conservé.
2. L'utilisatrice corrige le brouillon dans l'éditeur.
3. `export` relit le brouillon, contrôle texte, ordre de lecture, liens et intégrité, puis écrit le texte ATS et son rapport (SHA-256). Un contrôle en échec refuse l'export (code 4).

## Droits

- Profil maître en lecture seule, écriture dans `private/` uniquement ; aucun jeton partagé.
- Une modification manuelle est préservée : si le brouillon a changé depuis sa génération, `generate` n'écrase rien, écrit `candidate.json` et sort en code 3 ; la décision revient à l'utilisatrice.
- Aucune compétence, expérience, diplôme ou chiffre absent du profil n'est écrit : une exigence non couverte devient un écart (`partielle` : à confirmer, `absente` : absente du profil, à ne pas inventer).
