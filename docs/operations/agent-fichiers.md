# Dossier « Agent » lu par l'assistant (OpenCloud)

Chaque personne range dans le dossier `Agent` de son espace ce que son assistant peut lire. Lecture seule : trois
outils, lister `Agent`, lister un sous-dossier, lire un fichier texte (200 Ko au plus). Pas de PDF ni d'image.

Chaîne : assistant → `https://mcp.smadja.dev/fichiers/mcp` → échange du jeton chez Authentik → OpenCloud. Le compte
vient du jeton vérifié ; le chemin `/webdav/Agent/` est écrit dans la passerelle.

| Élément | Fichier |
|---|---|
| Identités, droit au groupe `family` | `k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml`, `apps-agent-fichiers.yaml` |
| Route et outils | `k8s/applications/platform/mcp-gateway/config.yaml` (`fichiers`), `opencloud-openapi.json` |
| Contrat | `tests/harness/mcp-gateway-contract-test.sh` |

## Mise en service

| # | Geste | Preuve |
|---|---|---|
| 1 | Fusionner les identités ; attendre leur application | `https://auth.smadja.dev/application/o/mcp-fichiers/jwks/` répond 200 (la passerelle lit ces clés au démarrage). Blueprint « Apps - Agent fichiers » appliqué avec succès après le démarrage du nouveau worker Authentik ; sinon, redémarrer le worker. `jwks/` en 200 ne prouve pas que le secret d’échange est pris en compte : seule l’étape 3 le prouve |
| 2 | Fusionner la route. Puis synchroniser à la main, dans l’Application `opencloud`, cette ressource seulement : `argocd app sync opencloud --resource cilium.io:CiliumNetworkPolicy:opencloud/opencloud`. Sans elle, toute lecture échoue | Un appel sans jeton à `/fichiers/mcp` répond 401 ; les autres routes répondent ; la règle `opencloud` admet `mcp-gateway`. Secret `mcp-gateway-fichiers` créé après le démarrage du pod : redémarrer la passerelle |
| 3 | Deux comptes de test, membres de `family`, un fichier de même nom dans chaque `Agent` | Chaque compte lit son fichier, jamais celui de l'autre ; un compte hors de `family` est refusé |
| 4 | La personne décide : ce que l'assistant lit part au fournisseur de son modèle | Elle connecte « Mes fichiers » dans Rakazo et accepte la page de consentement |

## Droit et accord

Le droit vient du groupe `family` : aucun groupe d'accord à part, rien à ajouter à la main. L'accord est le geste de
la personne, qui relie « Mes fichiers » et accepte la page de consentement. Cette page nomme la portée `fichiers` : les
fichiers du dossier « Agent », envoyés au fournisseur du modèle. La route exige cette portée. La population d'OpenCloud
reste vérifiée à l'échange. Un compte hors de `family`, même dans `professional`, est refusé.

**Connexion faite avant ce changement** : elle ne porte pas la portée. L'assistant voit une liste d'outils **vide, sans
erreur**, et le renouvellement du jeton ne donne pas la portée. Il faut **retirer** « Mes fichiers » des connecteurs,
puis **l'ajouter** de nouveau et accepter la page.

## Fermer

Une personne : elle supprime « Mes fichiers » dans ses connecteurs de Rakazo. L'assistant n'utilise plus son jeton, mais
Authentik garde le consentement (4 semaines : une nouvelle liaison passe sans la page) et le jeton de renouvellement
(30 jours, valable chez qui le détient). Pour les révoquer, dans l'administration d'Authentik, « Directory », « Users »,
la personne : onglet des consentements, supprimer celui de « Mes fichiers » ; onglet des jetons de renouvellement OAuth,
supprimer ceux de `mcp-fichiers`. Les jetons d'accès déjà émis expirent en 5 minutes. Libellés de l'interface :
NOT_TESTED. Pour fermer malgré elle : la sortir de `family` (retire aussi ses autres accès famille). Tout le monde :
retirer la route.

## Retirer l'ancien groupe `agent-fichiers`

Il n'est plus lié à rien dans Git. À faire plus tard, dans une autre PR :

1. Après application des blueprints, vérifier dans Authentik que `mcp-fichiers` et `mcp-fichiers-echange` ont une
   seule liaison, `family`, et que le groupe n'est lié à aucun autre objet.
2. Dans `apps-mcp-gateway.yaml`, remplacer la déclaration du groupe par
   `{model: authentik_core.group, state: absent, identifiers: {name: agent-fichiers}}` et retirer les deux liaisons
   `state: absent` de « Mes fichiers » (ici et dans `apps-agent-fichiers.yaml`). Ajuster
   `authentik-populations-contract-test.sh`. La suppression du groupe retire ses appartenances, pas les comptes.
