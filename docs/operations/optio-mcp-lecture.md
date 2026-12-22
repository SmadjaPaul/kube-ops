# Optio : lecture GitHub et Linear par la passerelle MCP (PLT-961)

## Conclusion

Les pods d'agent Optio peuvent lire GitHub et Linear par la route `optio` de `mcp-gateway`
(`http://mcp-gateway.mcp-gateway.svc.cluster.local:3000/optio/mcp`). Lecture seule, identité propre
(`optio-agents`), jamais celle de Hermes. Décision de Paul, 19/12/2026 ; durcissement plus tard si besoin.
Niveau atteint : STATIC. Le niveau RUNTIME reste à prouver (voir « Preuve »).

## Accès coupé (essai d'Optio de janvier 2027)

Aucun mandat ne nomme cet accès après le 31/12/2026. La connexion `passerelle-lecture` est à `enabled: false` et
`optio-secret-sync` ne copie plus `OPTIO_MCP_KEY`. Le reste de ce document décrit l'accès tel qu'il était.
Ordre à respecter :

1. Merger la PR qui coupe la connexion et la copie ; attendre un `optio-secret-sync` en succès après le merge.
2. Paul supprime dans Optio le secret global `OPTIO_MCP_KEY` et sa copie privée.

Dans l'autre ordre, l'ancien `optio-secret-sync` échoue et `OptioMaintenanceStale` se déclenche au bout d'une heure.
Ne pas supprimer le manifeste : avec `prune: false`, la connexion resterait telle quelle dans Optio.
Restent en place, sans clé utilisable côté Optio : la route `optio` de `mcp-gateway` et ses règles réseau.

## Authentification

Une clé statique vérifiée par la passerelle (`apiKey`, mode `strict`). Git ne contient que son
SHA-256 (`keyHash`) : une clé aléatoire de 256 bits ne s'en déduit pas. Aucun secret Doppler, aucun
ExternalSecret, aucun montage ajouté.

| Option | Pour | Contre |
|---|---|---|
| Clé statique, hachée dans Git (choisie) | Un fichier de config ; le pod envoie un en-tête fixe ; aucun nouveau secret côté passerelle | Pas d'expiration ni de lien à un utilisateur ; rotation manuelle |
| Authentik `client_credentials` | Jetons de 5 min, blueprint GitOps | Secret de client à créer hors Git, échange de jeton dans chaque pod, client confidentiel inédit dans le contrat de la passerelle |
| Clé générée dans le cluster (store `k8s-*`) | Aucun humain ne voit la valeur | Nouveau store, Role, garde Kyverno et tests, pour une seule clé |

Le contrat `tests/harness/mcp-gateway-contract-test.sh` exigeait un client Authentik par route : il admet
maintenant la route `optio` comme seule route à clé statique (`keyHash` seul, un chemin, aucun OAuth).
Ce test est élargi, pas affaibli : les autres routes sont contrôlées comme avant.

## Ce que la route permet

- GitHub : `get_file_contents`, `list_branches`, `list_commits`, `list_pull_requests`,
  `pull_request_read`, `list_issues`, `issue_read`, `search_repositories`, `search_code`.
- Linear (point d'accès `readonly`) : `list_issues`, `get_issue`, `list_projects`, `get_project`,
  `list_comments` (limite 1 à 10), `list_milestones`, `get_milestone`.
- RHDH (catalogue et TechDocs, cible `rhdh`, PLT-781) : `software-catalog-mcp-extras.query-catalog-entities`,
  `techdocs-mcp-extras.fetch-techdocs`, `techdocs-mcp-extras.retrieve-techdocs-content`,
  `techdocs-mcp-extras.analyze-techdocs-coverage`, `search.query`. Les tools servis en plus par RHDH
  (`catalog.*`) sont refusés par la passerelle et exclus du jeton côté RHDH (PLT-731).
- Aucune écriture : un outil absent de la liste est refusé et caché.

Les credentials amont GitHub et Linear sont ceux, en lecture seule, de la route `engineering` (déjà montés).

## RHDH : accès aux connaissances (PLT-781)

La cible `rhdh` pointe le service interne `rhdh-poc-developer-hub.rhdh-poc.svc.cluster.local:7007`
(`/api/mcp-actions/v1`). La passerelle porte le jeton d'agent de RHDH (`agent-headless`, déjà restreint aux
plugins de lecture dans `rhdh-poc/values.yaml`) : un pod Optio ne le voit jamais, il ne connaît que sa clé de
route. La même cible et la même liste d'outils sont sur la route `engineering` (Hermes).

| Élément | Où |
|---|---|
| Jeton | Secret généré `rhdh-poc-mcp-token` (clé `MCP_TOKEN`), copié par l'ExternalSecret `mcp-gateway-rhdh` via le store `k8s-rhdh-poc` (lecture du seul Secret nommé, namespace `mcp-gateway` seulement) ; aucune valeur dans Git ni Doppler |
| Réseau | sortie `mcp-gateway` vers `rhdh-poc` (`app.kubernetes.io/name: developer-hub`) port 7007 ; entrée de `rhdh-poc-backend` depuis `mcp-gateway` port 7007 |
| Garde | `eso-k8s-store-guard` et `repo-contract-eso-k8s-store-own-namespace` : ce store ne lit que `rhdh-poc-mcp-token` depuis `mcp-gateway` |

Les noms d'outils sont ceux relevés sur RHDH 2.1 (`<plugin>.<action>`, `docs/poc/backstage-rhdh-2026-12.md` d'Atlas).
Un client qui refuse le point dans un nom d'outil préfixé (`rhdh_techdocs-mcp-extras.fetch-techdocs`) ne verra pas ces
outils : à constater à la preuve RUNTIME.

## Portée GitHub

Le jeton de la cible `github` vient de l'App `smadja-engineering-read` (installation 171311133) et sa
liste fermée `repositories` (`k8s/applications/platform/mcp-gateway/external-secrets.yaml`) couvre 13 dépôts :
kube-ops, agent-harness, homelab-infra, Atlas, website, ha-config, mes-mots, Orilue, content-factory, homelab,
dev-toolchain, terraform-provider-polyfin, terraform-provider-aiostreams. Paul a étendu l'installation à ces
cinq derniers le 19/12/2026. `factory-platform`, `home-ops` et `terraform-provider-mastrafactory` sont archivés.

Un dépôt de la liste hors installation fait échouer la création du jeton, donc casserait aussi Hermes
Engineering : toute extension commence par l'installation (geste de Paul), puis une PR d'une ligne par dépôt
dans `repositories` et dans le test `engineering: perimetre GitHub different`.

## Gestes de Paul

1. Clé : le secret global Optio `OPTIO_MCP_KEY` (créé par Paul le 20/12/2026, valeur = la clé dont le SHA-256
   est dans `config.yaml`). Rien d'autre à coller.
2. Merger. La connexion `passerelle-lecture` (`optio/config/connection-passerelle-lecture.yaml`, config as
   code, PLT-963 lot 2, fournisseur `custom-mcp`) est lue par l'API à la minute suivante ; sans dépôt et avec
   une affectation sans type d'agent, elle atteint tous les dépôts et tous les agents (lecture). Chaque pod la
   reçoit dans `.mcp.json` : l'installation télécharge `scripts/lib/mcp-http-bridge.py` par `curl` (dépôt
   public, sans jeton) à un commit épinglé dans un fichier temporaire, contrôle son SHA-256 (`sha256sum -c`),
   puis le place par `mv` atomique ; `python3 -I` le lance en stdio avec `MCP_BRIDGE_URL`,
   `MCP_BRIDGE_TOKEN_ENV=OPTIO_MCP_KEY` et la clé. Un échec d'installation (réseau, SHA-256) n'est qu'un
   avertissement : le démarrage de la tâche n'en dépend pas, le serveur MCP est alors absent.
3. Où vit la clé et qui la voit. Valeur de référence : secret global `OPTIO_MCP_KEY` (déploiement). Copie
   d'exécution : UN secret de portée `user` de l'utilisateur Optio `12b02c53-…` (le propriétaire de 2 576 des
   2 577 tâches des 14 derniers jours), écrit par `optio-secret-sync` toutes les 15 min. Une connexion lit le
   secret du propriétaire du travail en premier ; seul le `.mcp.json` du pod d'un travail de cet utilisateur
   contient la clé. Un pod qui lit une entrée non fiable (`connectionSecrets: false`, revue d'une PR
   externe) ne reçoit aucun secret de connexion. Pas de secret de portée dépôt : il serait injecté dans
   l'environnement de tous les pods du dépôt. Un travail d'un autre propriétaire n'a pas la clé (le serveur ne démarre pas :
   le pont ne trouve pas la clé).
4. Pourquoi une connexion et pas un `McpServer`, et pourquoi une copie `user` : en 0.26.12 un secret « global »
   est celui du déploiement et seul l'espace fondateur (`default`) peut le choisir ; `ws-12b02c53` ne l'est pas.
   Un `McpServer` ne cherche le secret que par le dépôt de la tâche puis le déploiement : la clé ne serait
   jamais injectée.
5. Révocation et rotation : supprimer le secret global `OPTIO_MCP_KEY` (ou le rendre illisible) : au passage
   suivant, `optio-secret-sync` supprime la copie `user`, journalise `SYNC_STATUS=FAIL OPTIO_MCP_KEY global key
   unreadable` et termine en échec après le nettoyage habituel (`OptioMaintenanceStale` au bout d'une heure).
   Pour une rotation : nouvelle clé, nouveau `keyHash` dans `mcp-gateway/config.yaml`, puis mise à jour du secret
   global ; la copie suit en 15 min. Succès : `SYNC_STATUS=PASS OPTIO_MCP_KEY written|unchanged`.
6. Changer le pont : mettre à jour ensemble le SHA du commit et le SHA-256 dans `installCommand`
   (`sha256sum scripts/lib/mcp-http-bridge.py`). Limite connue : Optio écrit la clé dans `.mcp.json` du pod
   (exclu de git par Optio, lisible par l'agent).

## Consigne proposée pour les tâches (non appliquée ici)

À ajouter dans la consigne de tâche (`docs/operations/optio-intake.md`, `scripts/optio/dispatch.sh`, par leurs
propriétaires) :

> Pour lire un autre dépôt SmadjaPaul ou un ticket Linear, utilise le MCP en lecture : le serveur MCP `passerelle-lecture` (déjà dans `.mcp.json`), outils `get_file_contents`, `get_issue`, `list_comments` ; n'utilise pas `gh` pour les autres dépôts privés.

## Preuve (reste)

`NOT_TESTED` (RHDH) : ExternalSecret `mcp-gateway-rhdh` Ready, `tools/list` de la route `optio` avec les cinq outils `rhdh_*`, un appel `query-catalog-entities` et un `retrieve-techdocs-content` depuis un pod, puis le refus d'un outil `catalog.*`. Le volume `rhdh` est obligatoire : l'ExternalSecret doit être Ready avant le déploiement de la passerelle (sinon l'ancien pod continue de servir).

`NOT_TESTED` : téléchargement du pont par `curl` et `sha256sum` dans l'image d'un pod, écriture de la copie `user` par le CronJob, puis lecture réelle depuis une tâche Optio d'un fichier d'un autre dépôt privé et d'un ticket Linear.
Aussi `NOT_TESTED` : `agentgateway --validate-only` sur la config (image non lancée sur le Mac) ; le champ
`keyHash` est celui de la documentation officielle de l'application, version 1.8.1 non vérifiée. Si Argo CD
signale une config invalide, la passerelle garde l'ancien pod (ConfigMap à hash) : retirer la route `optio`.

## Rotation et retour arrière

- Rotation : générer une nouvelle clé, remplacer `keyHash`, mettre à jour le secret global `OPTIO_MCP_KEY` (la copie `user` suit en 15 min).
- Retour arrière : `enabled: false` dans le manifeste `Connection` (retirer le fichier ne supprime rien : `prune: false`), puis si besoin retirer la route `optio`, la règle d'entrée de
  `mcp-gateway/network-policy.yaml` et la règle de sortie de `optio/networkpolicy.yaml`.
