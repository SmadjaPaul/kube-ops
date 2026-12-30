# Guides de configuration par application

Un guide dit à un agent personnel comment aider **une personne** à configurer **une application**. Un fichier par
application et par sujet : `<application>-<sujet>.md`. Gabarit : [sure-boursobank.md](sure-boursobank.md).

## Forme d'un guide

1. **Conclusion** : ce que la personne obtient, et la durée.
2. **Qui fait quoi** : un tableau à deux colonnes, « L'agent » et « La personne ». Tout geste qui touche un
   identifiant, un secret ou un consentement est dans « La personne ».
3. **Prérequis** : l'état à vérifier avant de commencer (compte créé, adresse, version).
4. **Étapes** numérotées, une action par étape. L'agent dit l'étape, attend « fait », passe à la suivante.
5. **Preuve de réussite** : ce que la personne voit à l'écran quand c'est bon.
6. **En cas d'échec** et **Arrêter / révoquer**.
7. **Niveau de preuve** : `STATIC` à `USER`, et ce qui n'est pas testé.

## Règles communes (toutes applications)

- La personne se connecte elle-même aux services tiers (banque, compte, fournisseur). L'agent ne demande, ne voit,
  ne retient et ne saisit jamais un mot de passe, un code, une clé privée ou un certificat.
- Aucune donnée financière, aucun identifiant et aucun solde dans un dépôt, un ticket ou un journal. Un guide cite des
  noms de réglages, jamais des valeurs.
- L'agent lit d'abord le guide, puis l'état réel de l'application avec ses outils en lecture. Il ne suppose pas.
- Une personne a ses propres comptes tiers : un agent n'utilise jamais ceux d'une autre personne.
- Un guide dont une étape n'a pas été vue de bout en bout le dit (`NOT_TESTED`).

## Où les agents le lisent

Les agents de la plateforme lisent ce dépôt. Les agents des proches reçoivent le texte court de
`k8s/applications/platform/mcp-gateway/accueil.json` (`get_guide_application`, voir
[assistants-acces](../operations/assistants-acces.md)). Un guide d'ici est relié à `accueil.json` seulement quand une
personne en a besoin ; pas avant.
