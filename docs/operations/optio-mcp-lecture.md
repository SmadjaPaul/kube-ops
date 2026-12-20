# Optio : lecture GitHub et Linear par la passerelle MCP (PLT-961)

## Conclusion

Les pods d'agent Optio peuvent lire GitHub et Linear par la route `optio` de `mcp-gateway`
(`http://mcp-gateway.mcp-gateway.svc.cluster.local:3000/optio/mcp`). Lecture seule, identité propre
(`optio-agents`), jamais celle de Hermes. Décision de Paul, 19/12/2026 ; durcissement plus tard si besoin.
Niveau atteint : STATIC. Le niveau RUNTIME reste à prouver (voir « Preuve »).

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
- Aucune écriture : un outil absent de la liste est refusé et caché.

Les credentials amont sont ceux, en lecture seule, de la route `engineering` (déjà montés).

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
   reçoit dans `.mcp.json` : l'installation récupère `scripts/lib/mcp-http-bridge.py` à un commit épinglé par
   `gh api` (jeton GitHub du pod), puis `python3 -I` le lance en stdio avec `MCP_BRIDGE_URL`,
   `MCP_BRIDGE_TOKEN_ENV=OPTIO_MCP_KEY` et la clé. Un échec d'installation n'est qu'un avertissement :
   le démarrage de la tâche n'en dépend pas.
3. Pourquoi une connexion et pas un `McpServer` : en 0.26.12, un secret « global » est celui du déploiement et
   seul l'espace fondateur (`default`) peut le choisir ; `ws-12b02c53` ne l'est pas. Un `McpServer` ne cherche
   le secret que par le dépôt de la tâche, puis par le déploiement (refusé ici) : la clé ne serait jamais
   injectée. Une connexion cherche le secret du dépôt de la tâche puis le global, avec la même limite. Le
   CronJob `optio-secret-sync` copie donc `OPTIO_MCP_KEY` en secret propre à chacun des dépôts de l'espace
   (`SYNC_STATUS=PASS OPTIO_MCP_KEY repos=9 written=…` dans son journal ; `SKIP` si la clé globale manque).
   Un dépôt ajouté reçoit sa copie au passage suivant (15 min).
4. Changer le pont : mettre à jour le SHA complet dans `installCommand` après le merge du changement du fichier.
   Limite connue : Optio écrit la clé dans `.mcp.json` du pod (exclu de git par Optio, lisible par l'agent).

## Consigne proposée pour les tâches (non appliquée ici)

À ajouter dans la consigne de tâche (`docs/operations/optio-intake.md`, `scripts/optio/dispatch.sh`, par leurs
propriétaires) :

> Pour lire un autre dépôt SmadjaPaul ou un ticket Linear, utilise le MCP en lecture : le serveur MCP `passerelle-lecture` (déjà dans `.mcp.json`), outils `get_file_contents`, `get_issue`, `list_comments` ; n'utilise pas `gh` pour les autres dépôts privés.

## Preuve (reste)

`NOT_TESTED` : récupération du pont par `gh api` dans un pod (jeton et image), puis lecture réelle depuis une tâche Optio d'un fichier d'un autre dépôt privé et d'un ticket Linear.
Aussi `NOT_TESTED` : `agentgateway --validate-only` sur la config (image non lancée sur le Mac) ; le champ
`keyHash` est celui de la documentation officielle de l'application, version 1.8.1 non vérifiée. Si Argo CD
signale une config invalide, la passerelle garde l'ancien pod (ConfigMap à hash) : retirer la route `optio`.

## Rotation et retour arrière

- Rotation : générer une nouvelle clé, remplacer `keyHash`, mettre à jour le secret global `OPTIO_MCP_KEY` (les copies par dépôt suivent en 15 min).
- Retour arrière : `enabled: false` dans le manifeste `Connection` (retirer le fichier ne supprime rien : `prune: false`), puis si besoin retirer la route `optio`, la règle d'entrée de
  `mcp-gateway/network-policy.yaml` et la règle de sortie de `optio/networkpolicy.yaml`.
