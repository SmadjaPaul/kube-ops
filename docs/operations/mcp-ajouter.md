# Passerelle MCP : ajouter un service ou un agent

Tout passe par `k8s/applications/platform/mcp-gateway/` (abrégé `mcp-gateway/`). La liste des routes et des outils
est dans [`config.yaml`](../../k8s/applications/platform/mcp-gateway/config.yaml) ; ne pas la recopier ailleurs.
Qui peut lire quoi : [assistants-acces.md](assistants-acces.md).

## Règles

- Une clé dédiée par service, aux droits les plus faibles que le service permet. La passerelle la tient ; si
  l'adaptateur doit la lire lui-même, il la porte et seule la passerelle le joint. Aucun jeton de service chez l'agent.
- Accès d'un proche à ses propres données : une clé **calculée** par personne, rien à créer ni à coller
  ([assistants-acces.md](assistants-acces.md)). Une seule exception à clé collée : le connecteur Recettes
  (`/recettes/mcp`, [recettes-assistant.md](recettes-assistant.md)), accord du propriétaire du 26/12/2026. Toute autre
  clé collée demande un nouvel accord.
- Refus par défaut : un outil absent des règles est refusé.
- Outils nommés un par un. Élargir un droit modifie aussi le test de contrat, dans la même revue.
- Pas de compte de service par agent : un nouvel agent réutilise les clés tenues par la passerelle.

## Natif ou adaptateur

- MCP natif : le service sert lui-même MCP et accepte une clé que la passerelle envoie (exemple : Postmill).
- Adaptateur : sinon. C'est un pod de plus, image épinglée par digest et revue (exemples : BookOrbit, RomM, agenda).

## Service natif

Exemple : commit `6685636cf` (#3001, Postmill).

1. `mcp-gateway/config.yaml` : cible, règles `allow` outil par outil, gardes sur les arguments, `backendAuth`.
2. `mcp-gateway/external-secrets.yaml` : la clé depuis Doppler (`sync-wave: "-1"`).
3. `mcp-gateway/deployment.yaml` : volume de la clé, en fichier.
4. `mcp-gateway/network-policy.yaml` : sortie vers le service.
5. La politique réseau du service (`.../<service>/networkpolicy.yaml`) : entrée depuis la passerelle.
6. `tests/harness/mcp-gateway-contract-test.sh` : outils, cible, gardes attendus.
7. La page de la route (`mcp-claude-cloud.md` pour `claude-cloud`). La clé existe dans Doppler avant la fusion.

## Adaptateur

Exemple : commit `15ad80fa6` (#3020, BookOrbit, agenda, RomM, Immich).

1. Par défaut, `mcp-gateway/<nom>-mcp.yaml`, dans le namespace de la passerelle (modèle : `calendar-mcp.yaml`) :
   Deployment, Service, politique réseau fermée, ExternalSecret si l'adaptateur porte la clé ; puis la ligne dans
   `mcp-gateway/kustomization.yaml`. Les adaptateurs déjà posés à côté de leur service y restent.
2. `mcp-gateway/config.yaml` : cible et règles ; `backendAuth` si la passerelle tient la clé.
3. `mcp-gateway/network-policy.yaml` : sortie vers l'adaptateur. `mcp-gateway/deployment.yaml` : seulement pour un
   fichier de clé monté dans la passerelle.
4. Entrée du service depuis l'adaptateur (`.../bookorbit/networkpolicy.yaml`, `.../immich/allow-immich-access.yaml`).
5. Rien de plus dans ce namespace : il est déjà exclu de la règle réseau commune. Ailleurs seulement, exclure
   l'adaptateur de `k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml` ; dans le namespace `media`, l’exclure aussi de `k8s/infrastructure/network/policies/applications/media/media/allow-media-access.yaml`.
6. S'il traite du contenu personnel : retirer ses journaux de l'ingestion (`monitoring/alloy/values.yaml`).
7. Tests `mcp-gateway-contract-test.sh` et, pour une route Rakazo, `agentgateway-rakazo-route-test.sh`.
8. La page de la route ([rakazo-plt-985.md](rakazo-plt-985.md) pour les routes Rakazo).

## Agent de mêmes droits

Deux PR, dans cet ordre : l'identité est appliquée avant sa route, car la passerelle lit les clés de signature au
chargement. Une route a son propre client OAuth ; une audience n'est jamais partagée entre routes. Un agent technique
de plus n'a pas de route : il rejoint celle de la plateforme ([assistants-acces.md](assistants-acces.md)).

PR 1, exemple : commit `2b543dc30` (#2967).

1. `k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml` : client public PKCE, application,
   liaison au seul groupe du propriétaire, adresses de retour en mode strict.
2. `k8s/infrastructure/auth/authentik/extra/authentik-objects.inventory.tsv`.
3. `tests/harness/mcp-gateway-contract-test.sh` : `IDENTITIES_FIRST` et `REDIRECTS`.

PR 2, exemple : commit `a40198a1c` (#2966).

1. `mcp-gateway/config.yaml` : la route ; reprendre les règles existantes par leurs ancres YAML (`*ha_read`, etc.).
2. `tests/harness/mcp-gateway-contract-test.sh` : attentes de la route ; vider `IDENTITIES_FIRST`.

L'adresse et le client OAuth d'un agent ne changent pas quand un service s'ajoute à sa route.

## Test local

```bash
AGENTGATEWAY_BIN=<binaire, version épinglée dans mcp-gateway/deployment.yaml> \
  uv run -q --no-project --with pyyaml bash tests/harness/mcp-gateway-contract-test.sh
mise run check
```

Sans `AGENTGATEWAY_BIN`, les gardes ne sont pas jouées (`NOT_TESTED`). Les amonts du test sont factices.
La CI les joue (job `passerelle-mcp`) : `<cas> code=L<ligne>` donne la ligne dans le second bloc Python. Une montée
d’agentgateway change aussi `scripts/ci-install-agentgateway.sh`.

## Preuve après fusion

1. `just verify-delivery homelab mcp-gateway`, et la même commande pour l'application du service modifiée.
2. Pour une nouvelle identité : vérifier que le blueprint est appliqué avant la première connexion.
3. Depuis l’agent (tout point non joué est écrit `NOT_TESTED`) : les outils attendus sont listés, une
   lecture réussit, un outil non admis est refusé. Si les
   nouveaux outils n'apparaissent pas, recharger le serveur MCP dans le client (dans Rakazo : NOT_TESTED).
4. Un service arrêté ne doit pas fermer les autres (`failureMode: failOpen`).

## Ordre et démarrage (PLT-1160)

agentgateway charge au démarrage les JWKS de toutes les routes et s'arrête si un seul échoue : une route sans client Authentik fait tomber la passerelle entière. Règle : créer le client Authentik (blueprint appliqué) avant de fusionner la route. Un initContainer `attendre-authentik` attend Authentik jusqu'à 10 minutes, ce qui couvre le redémarrage de l'hôte ; il ne remplace pas la règle. Preuve de fin : redémarrer la passerelle avec Authentik arrêté, `RUNTIME`, `NOT_TESTED`. Les journaux du conteneur agentgateway ne sont pas dans Loki (suite à faire).

## Retour arrière

1. PR qui annule le commit (`git revert`). Pour un agent : la route d'abord, l'identité ensuite.
2. Vérifier que le pod de l'adaptateur retiré a disparu.
3. Révoquer la clé dans le service, puis la retirer de Doppler.
4. Les objets Authentik déjà créés restent : leur suppression est une décision séparée.
