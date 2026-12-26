# Dossier « Agent » lu par l'assistant (OpenCloud)

Chaque personne range dans le dossier `Agent` de son espace ce que son assistant peut lire. Lecture seule : trois
outils, lister `Agent`, lister un sous-dossier, lire un fichier texte (200 Ko au plus). Pas de PDF ni d'image.

Chaîne : assistant → `https://mcp.smadja.dev/fichiers/mcp` → échange du jeton chez Authentik → OpenCloud. Le compte
vient du jeton vérifié ; le chemin `/webdav/Agent/` est écrit dans la passerelle.

| Élément | Fichier |
|---|---|
| Identités, groupe `agent-fichiers` | `k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml`, `apps-agent-fichiers.yaml` |
| Route et outils | `k8s/applications/platform/mcp-gateway/config.yaml` (`fichiers`), `opencloud-openapi.json` |
| Contrat | `tests/harness/mcp-gateway-contract-test.sh` |

## Mise en service

| # | Geste | Preuve |
|---|---|---|
| 1 | Fusionner les identités ; attendre leur application | `https://auth.smadja.dev/application/o/mcp-fichiers/jwks/` répond 200 (la passerelle lit ces clés au démarrage). Blueprint « Apps - Agent fichiers » appliqué avec succès après le démarrage du nouveau worker Authentik ; sinon, redémarrer le worker. `jwks/` en 200 ne prouve pas que le secret d’échange est pris en compte : seule l’étape 3 le prouve |
| 2 | Fusionner la route. Puis synchroniser à la main, dans l’Application `opencloud`, cette ressource seulement : `argocd app sync opencloud --resource cilium.io:CiliumNetworkPolicy:opencloud/opencloud`. Sans elle, toute lecture échoue | Un appel sans jeton à `/fichiers/mcp` répond 401 ; les autres routes répondent ; la règle `opencloud` admet `mcp-gateway`. Secret `mcp-gateway-fichiers` créé après le démarrage du pod : redémarrer la passerelle |
| 3 | Deux comptes de test, membres du groupe et de `family`, un fichier de même nom dans chaque `Agent` | Chaque compte lit son fichier, jamais celui de l'autre ; un compte hors du groupe est refusé |
| 4 | Ajouter une personne au groupe, après son accord : ce que l'assistant lit part au fournisseur de son modèle | La personne connecte « Mes fichiers » dans Rakazo et accepte la page de consentement |

## Fermer

Une personne : la retirer du groupe `agent-fichiers` ; ses lectures s'arrêtent en quelques minutes, le temps que les
jetons déjà émis expirent. Tout le monde : retirer la route.
