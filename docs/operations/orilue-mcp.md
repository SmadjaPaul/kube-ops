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
| Serveur, un seul processus | `deployment.yaml`, `service.yaml`, `externalsecret.yaml` |
| Deux comptes PostgreSQL | `database/` |
| Réseau | `networkpolicy.yaml`, `gateway/networkpolicy.yaml`, `database/networkpolicy.yaml` |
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

### 1. Serveur (`serveur`)

Deux PR, avec les migrations entre elles.

1. Première PR : importer `database/` dans `pg-shared-homelab/kustomization.yaml`, et ajouter `pg-orilue--mcp-reader` et
   `pg-orilue--mcp-writer` à son `eso-k8s-reader-rbac.yaml`. Dans `cluster.yaml`, ajouter les rôles sans connexion
   `orilue_direction_writer` et `orilue_agent_reader`, puis les deux comptes, chacun relié à son mot de passe :

   ```yaml
   - name: orilue_mcp_reader
     ensure: present
     login: true
     superuser: false
     createdb: false
     createrole: false
     inRoles: [orilue_agent_reader]
     passwordSecret: {name: pg-orilue--mcp-reader}
   - name: orilue_mcp_writer
     ensure: present
     login: true
     superuser: false
     createdb: false
     createrole: false
     inRoles: [orilue_direction_writer]
     passwordSecret: {name: pg-orilue--mcp-writer}
   ```

2. Un administrateur recrée l'identité `orilue_migration`, retirée après la `0009`, passe les migrations `0010` puis `0011`, comme dans
   [orilue-api.md](orilue-api.md), retire l'identité, et donne `CONNECT` sur la base aux deux comptes. Puis dbt ouvre `health_summary` et
   `tasks` à `orilue_agent_reader`.
3. Seconde PR : exclure
   `orilue-mcp` de `clusterwide-dns-kubeapi`. Importer `k8s/optional/orilue-mcp` dans `k8s/applications/platform/orilue/kustomization.yaml`,
   et l'ajouter aux `extraPaths` de son `argocd-app.yaml`.

`PGSERVICEFILE` nomme un fichier de deux services, `orilue_mcp_reader` et `orilue_mcp_writer` : chacun donne son compte et son mot de
passe. Au démarrage, le processus refuse un compte qui a une autre appartenance que la sienne. Garder **un seul replica** : les limites
d'appels (60 par minute, dont 20 écritures) sont en mémoire, et deux processus les doubleraient. Ensuite, rejouer la preuve d'isolation
d'Orilue (`access/agent-reader`).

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
