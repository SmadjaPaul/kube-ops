# Format des recettes (JSON schema.org Recipe, étendu)

Un fichier `recettes/<groupe>.json` contient une liste d'objets :

```json
{
  "@type": "Recipe",
  "name": "Soupe lentilles corail curry (Monsieur Cuisine)",
  "description": "1-2 phrases.",
  "recipeYield": "4 portions",
  "prepTime": "PT10M",
  "cookTime": "PT25M",
  "totalTime": "PT35M",
  "recipeIngredient": ["200 g de lentilles corail", "1 oignon (100 g)"],
  "recipeInstructions": [{"@type": "HowToStep", "name": "Titre court", "text": "Étape détaillée."}],
  "keywords": ["batch", "soupe", "monsieur-cuisine", "proteines"],
  "nutrition": {"calories": "380 kcal", "proteinContent": "24 g"},
  "x_cuisine": {
    "appareil": ["Monsieur Cuisine", "Instant Pot", "four", "plaque", "mixeur plongeant", "micro-ondes"],
    "conservation": "Frigo 4 jours, congélation 3 mois ; bac hermétique 1 L",
    "rechauffage": "Micro-ondes 2 min 30 à pleine puissance, en remuant à mi-temps",
    "notes": "Texte libre."
  }
}
```

Règles : quantités en g/ml/cuillères, ingrédients complets (une recette = tous les ingrédients utilisés) ;
`recipeYield` = portions (1 portion = 1 repas d'un adulte) ; protéines par portion dans `nutrition.proteinContent`
(estimation, arrondie) ; `keywords` = étiquettes parmi : batch, soupe, sauce, base, instant-pot, four, monsieur-cuisine,
plaque, proteines, midi, soir, petit-dejeuner, vegetarien, congelable, seance-batch.
Réglages Monsieur Cuisine en clair : « 100 °C, vitesse 2, sens inverse, 15 min ».
Les séances de batch ont le mot-clé `seance-batch` : voir leur contenu dans le brief des séances.
Contenu original, rédigé pour ce dépôt ; aucune reprise de texte d'un livre ou d'un site.
