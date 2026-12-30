# Recettes Mealie (cuisine de po) et importeur

Données versionnées : `recettes/*.json` (34 recettes originales : 14 bases Monsieur Cuisine, 3 séances de batch avec leurs composantes). Format : [SCHEMA.md](SCHEMA.md). Matériel visé : Monsieur Cuisine (Lidl), four chaleur tournante, Instant Pot, 3 plaques, mixeur plongeant, micro-ondes. Chaque séance de batch liste ustensiles et bacs (« bac 1, bac 2… ») dans son étape 0.

Importeur : `mealie_import.py` (idempotent par slug, aucune suppression, aucune adresse lue). Test : `python3 -I test_mealie_import.py`.

```bash
python3 -I mealie_import.py --dry-run 'recettes/*.json'      # plan, sans réseau
python3 -I mealie_import.py --emit-calls 'recettes/*.json'   # JSONL createRecipe/updateRecipe pour le connecteur « Ma cuisine »
MEALIE_TOKEN=… python3 -I mealie_import.py --base-url https://… 'recettes/*.json'
```

## Pièges durables

- La route `cuisine` de la passerelle n'importe pas d'adresse (`POST /recipes/create/url` absent) : les recettes sont écrites par nous, puis créées par nom (`createRecipe`) et remplies (`updateRecipe` = `PATCH`).
- La liste fermée de la passerelle n'a pas de création d'étiquette : les mots-clés sont écrits dans la description (« Étiquettes : … ») ; `--with-tags` tente de poser de vraies étiquettes (NOT_TESTED).
- Le rôle `x_cuisine` (appareils, conservation, réchauffage) devient des notes Mealie. Protéines par portion : estimations.
- Statut : STATIC (tests hors ligne). Aucune écriture dans Mealie n'a été prouvée (RUNTIME NOT_TESTED).
