# Outils d'Orilue pour l'agent personnel (PLT-1185)

Statut : **préparé, pas en service**. De `k8s/optional/orilue-mcp`, seul `database/` est importé. Décisions et conditions : ADR 0015 du
dépôt Orilue.

Chaîne : Rakazo → `/orilue/mcp` (connexion Authentik, aucune clé) → échange du jeton chez Authentik → Orilue, qui relit la
délégation à chaque appel.

| Élément | Fichier de `k8s/optional/orilue-mcp` |
|---|---|
| Trois clients, Paul seul | `auth/authentik-blueprint.staged.yaml` |
| Secret d'échange, créé dans le cluster | `auth/oidc-mcp-gateway--orilue.yaml`, `gateway/externalsecret.yaml` |
| Route, outils et gardes | `gateway/route.staged.yaml` |
| Serveur, un seul processus | `deployment.yaml`, `service.yaml`, `externalsecret.yaml` |
| Mots de passe des deux comptes PostgreSQL | `database/` |
| Réseau | `networkpolicy.yaml`, `gateway/networkpolicy.yaml`, `database-network/` |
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

Attendu : `ORILUE_AGENT_ESSAI=PASS`, code 0. Un `FAIL` arrête la mise en service. Non couverts : la page de connexion, la passerelle
réelle, Orilue.

## Exposition

La route vit sur `mcp.smadja.dev` (Gateway interne). Mais les pods `cloudflared` atteignent déjà le port 3000 de la passerelle :
le réseau ne suffit donc pas à fermer la route. La barrière est le jeton Authentik, exigé en mode `strict` pour la seule audience
`mcp-orilue`, puis la délégation dans Orilue. Le serveur lui-même n'est joignable que par la passerelle et le nœud.

## Mise en service

Accord de Paul avant l'étape 2. Le contrat a un verrou par étape, `OPEN` dans `tests/harness/orilue-mcp-route-test.sh` : la PR de
l'étape met le sien à `True`, dans l'ordre. Le contrat refuse un fichier importé trop tôt, et un verrou ouvert sans import.

### 0. Comptes (`comptes`, verrou ouvert)

Les deux comptes sont dans `cluster.yaml`, un rôle chacun, avec un mot de passe généré par `database/`. Aucun serveur ne s'en sert.

1. Après la synchronisation, un administrateur passe les migrations `0010` et `0011` : le SQL donne aussi `CONNECT` aux deux comptes
   ([orilue-api.md](orilue-api.md)).
2. Refaire la preuve d'isolation : `proof_day.py prove` doit annoncer `orilue_mcp_reader: to be proved here` et `orilue_mcp_writer: to be proved here`, puis `PASS access/agent-reader`,
   `PASS access/direction-writer` et `ISOLATION_PASS`, code 0, sans ligne `absent`. `proof_day.py check` doit ensuite rendre `GONE`.
   Outil : Orilue, commit fusionné `f1f3f4f9247c78ffdaea1ef9ce4c840090964827` (Orilue#31). Celui du commit `81596a5` refuse une base où ces comptes existent.

### 1. Serveur (`serveur`)

Une seule PR, sans SQL. La preuve est déjà faite avec ces comptes : ne pas la refaire si les droits n'ont pas changé.

1. Dans `pg-shared-homelab` : importer `k8s/optional/orilue-mcp/database-network`, et ajouter `pg-orilue--mcp-reader` et
   `pg-orilue--mcp-writer` à `eso-k8s-reader-rbac.yaml`.
2. Exclure `orilue-mcp` de `clusterwide-dns-kubeapi`. Importer `k8s/optional/orilue-mcp` dans `k8s/applications/platform/orilue/kustomization.yaml`,
   et l'ajouter aux `extraPaths` de son `argocd-app.yaml`.

Ensuite, dbt ouvre `health_summary` et `tasks` à `orilue_agent_reader`.

`PGSERVICEFILE` nomme un fichier de deux services, `orilue_mcp_reader` et `orilue_mcp_writer` : chacun donne son compte et son mot de
passe. Au démarrage, le processus refuse un compte qui a une autre appartenance que la sienne. Garder **un seul replica** : les limites
d'appels (60 par minute, dont 20 écritures) sont en mémoire, et deux processus les doubleraient.

### 2. Identités (`identites`)

Copier le blueprint vers `k8s/infrastructure/auth/authentik/extra/blueprints/apps-orilue-agent.yaml` (le contrat exige la même
donnée dans les deux), le lister dans `extra/kustomization.yml`, et y importer `k8s/optional/orilue-mcp/auth`. Ajouter
`oidc-mcp-gateway--orilue` à `extra/eso-k8s-reader-rbac.yaml` et à `values.yaml` (`envFrom` et rechargement), et les trois clients à
l'inventaire. Attendre que `https://auth.smadja.dev/application/o/mcp-orilue/jwks/` réponde 200 : sinon la passerelle entière ne
démarre plus.

### 3. Route (`route`)

Importer `k8s/optional/orilue-mcp/gateway` dans `mcp-gateway/kustomization.yaml`. Lire `MCP_ORILUE_CLIENT_SECRET` dans `deployment.yaml`
(`optional: true`) et ajouter son Secret au rechargement. Copier la route telle quelle dans `config.yaml`, et l'ajouter à
`mcp-gateway-contract-test.sh`.

### 4. Ouvrir l'espace et prouver

1. `scripts/person_space.py` d'Orilue relie les deux sujets au même compte (`orilue-api` et `orilue-agent` ont deux émetteurs) et crée la
   délégation de l'agent `mcp-orilue`. D'abord pour une personne fictive.
2. Cette personne se connecte : `mon_cap` répond, et le journal montre `actor=agent:<délégation>`. `modifier` demande l'accord dans Rakazo.
3. Révoquer la délégation pendant la session, et mesurer le délai jusqu'au 403.

## Couper

| Geste | Effet |
|---|---|
| Révoquer la délégation dans Orilue | prochain appel refusé ; un appel déjà admis vit 5 secondes au plus. Coupe tous les assistants de la route |
| Sortir la personne du groupe du propriétaire | plus d'échange ; la passerelle réutilise le jeton gardé 5 minutes au plus, et il expire en 10. Coupe aussi ses autres routes |
| Retirer la route de `config.yaml` | tout le monde, après synchronisation |
