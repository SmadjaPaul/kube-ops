# Recettes Mealie (cuisine de po) et importeur

Données : `recettes/*.json`, contenu original. Format : [SCHEMA.md](SCHEMA.md). Matériel : Monsieur Cuisine, four chaleur tournante, Instant Pot, 3 plaques, mixeur plongeant, micro-ondes. Chaque séance de batch liste ustensiles et bacs (« bac 1, bac 2… ») à l'étape 0.

```bash
python3 -I mealie_import.py --dry-run 'recettes/*.json'      # plan, sans réseau
python3 -I mealie_import.py --emit-calls 'recettes/*.json'   # JSONL createRecipe/updateRecipe
python3 -I mealie_mcp_import.py start                        # adresse d'autorisation (la personne se connecte)
python3 -I mealie_mcp_import.py run '<adresse de rappel>' 'recettes/*.json'
```

`mealie_mcp_import.py` passe par la route `/cuisine/mcp` avec le compte de la personne (OAuth PKCE, aucune clé collée, aucun jeton affiché). Idempotent (`readRecipe` d'abord), sans suppression. Test hors ligne : `python3 -I test_mealie_import.py`.

## Pièges durables

- La route n'importe pas d'adresse : on crée par nom (`createRecipe`) puis on remplit (`updateRecipe`).
- `updateRecipe` n'accepte que `name`, `description` (2000), `recipeYield`, `recipeIngredient[{note ≤ 300}]` et `recipeInstructions[{text ≤ 2000}]`. Temps, étiquettes, appareils, conservation et protéines sont donc écrits dans la description et en dernière étape ; les textes longs sont coupés.
- Pas de création d'étiquette par la route : les mots-clés restent dans la description.
- Le rappel OAuth de `mcp-cuisine` est `https://ai.smadja.dev/mcp/oauth/callback` : la personne copie l'adresse de la page d'arrivée.
- Statut : STATIC. Écriture dans Mealie : RUNTIME NOT_TESTED.
