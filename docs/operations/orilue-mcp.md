# Outils d'Orilue pour l'agent personnel (PLT-1185)

Statut : **préparé, pas en service**. Rien de `k8s/optional/orilue-mcp` n'est importé. Décisions et conditions : ADR 0015 du
dépôt Orilue.

Chaîne : Rakazo → `/orilue/mcp` (connexion Authentik, aucune clé) → échange du jeton chez Authentik → Orilue, qui relit la
délégation à chaque appel.

| Élément | Fichier de `k8s/optional/orilue-mcp` |
|---|---|
| Trois clients, Paul seul | `auth/authentik-blueprint.staged.yaml` |
| Secret d'échange, créé dans le cluster | `auth/oidc-mcp-gateway--orilue.yaml`, `gateway/externalsecret.yaml` |
| Route, outils et gardes | `gateway/route.staged.yaml` |
| Réseau | `networkpolicy.yaml`, `gateway/networkpolicy.yaml` |
| Contrat | `tests/harness/orilue-mcp-route-test.sh` |

## Ce que l'échange sait faire (Authentik 2026.11.1, agentgateway 1.8.1)

- Authentik écrit `act` quand la requête porte un
  [`actor_token`](https://github.com/goauthentik/authentik/blob/version/2026.11.1/authentik/providers/oauth2/token/token_exchange.py).
  La passerelle ne peut pas fournir ce jeton seule : elle exige une
  [adresse absolue](https://github.com/agentgateway/agentgateway/blob/v1.8.1/crates/agentgateway/src/http/auth/oauth/mod.rs)
  comme type, et celui d'Authentik n'en est pas une.
- Voie retenue : le client `orilue-agent` écrit lui-même `act`, une constante. Elle veut dire « venu par cette route », pas
  « tel assistant ».
- Joué le 01/01/2027 sur le code d'Authentik 2026.11.1, en local : `PASS`. Sur la plateforme : `NOT_TESTED`.

## Essai sur la plateforme

À lancer par un agent admin sous mandat, **avant** toute mise en service, depuis un clone de homelab-infra voisin de kube-ops.
L'essai charge le blueprint, crée deux personnes fictives et joue l'échange et les refus, dans une transaction toujours annulée :
rien ne reste, même après une coupure. Il dure quelques secondes et n'affiche ni jeton ni secret.

```bash
cd homelab-infra
K=../kube-ops
just kubectl -n auth exec -i deploy/authentik-worker -- \
  ak shell -c "$(cat $K/scripts/orilue-agent-essai.py)" \
  < $K/k8s/optional/orilue-mcp/auth/authentik-blueprint.staged.yaml
```

Attendu : `ORILUE_AGENT_ESSAI=PASS`, code 0. Un `FAIL` arrête le projet de route. Non couverts : la page de connexion, la passerelle
réelle, Orilue.

## Mise en service

Accord de Paul avant l'étape 2. Chaque étape est une PR, appliquée avant la suivante.

0. Prérequis, côté Orilue : une image qui lance `orilue-mcp`, la migration `0010`, les rôles PostgreSQL de l'ADR 0015, et la preuve
   d'isolation mise à jour pour le lecteur. Aucun n'existe ici.
1. Serveur : ajouter le Deployment `orilue-mcp` (modèle : `k8s/optional/orilue-api/deployment.yaml`) avec
   `ORILUE_OIDC_ISSUER=https://auth.smadja.dev/application/o/orilue-agent/`, `ORILUE_OIDC_JWKS_URL` = la même adresse suivie de
   `jwks/`, `ORILUE_OIDC_AUDIENCE=orilue-agent`, `ORILUE_OIDC_DELEGATED_PARTIES=orilue-agent`, `ORILUE_READ_SCOPE=orilue.read`, et
   **sans** `ORILUE_OIDC_AUTHORIZED_PARTIES`. Exclure `orilue-mcp` de `clusterwide-dns-kubeapi`, l'admettre côté PostgreSQL, puis
   importer le dossier dans `k8s/applications/platform/orilue`.
2. Identités : passer `DORMANT` à `False` dans le contrat ; déplacer le blueprint vers `blueprints/apps-orilue-agent.yaml`, le lister
   avec le secret dans `extra/kustomization.yml`, l'ajouter à `eso-k8s-reader-rbac.yaml`, à `values.yaml` (`envFrom`, rechargement) et à
   l'inventaire. Attendre que `https://auth.smadja.dev/application/o/mcp-orilue/jwks/` réponde 200 : sinon la passerelle entière
   ne démarre plus.
3. Route : importer `gateway/` dans `mcp-gateway/kustomization.yaml`, lire `MCP_ORILUE_CLIENT_SECRET` dans `deployment.yaml`
   (`optional: true`), recopier la route dans `config.yaml`, et l'ajouter à `mcp-gateway-contract-test.sh`.
4. Dans Orilue : relier le sujet de `orilue-agent` au même compte que celui de `orilue-api` (l'émetteur diffère, sinon l'espace est
   vide), puis créer la délégation de l'agent `mcp-orilue`.
5. Preuve, avec une personne fictive : `mon_cap` répond, et le journal d'Orilue montre `actor=agent:<délégation>` ; `modifier` demande
   l'accord dans Rakazo ; révoquer la délégation pendant la session, et mesurer le délai jusqu'au 403.

## Couper

| Geste | Effet |
|---|---|
| Révoquer la délégation dans Orilue | prochain appel refusé ; un appel déjà admis vit 5 secondes au plus. Coupe tous les assistants de la route |
| Sortir la personne du groupe du propriétaire | plus d'échange ; la passerelle réutilise le jeton gardé 5 minutes au plus, et il expire en 10. Coupe aussi ses autres routes |
| Retirer la route de `config.yaml` | tout le monde, après synchronisation |
