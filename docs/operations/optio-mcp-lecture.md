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

## Portée GitHub : ce qui manque

Le jeton de la cible `github` vient de l'App `smadja-engineering-read` (installation 171311133) et sa
liste `repositories` (`k8s/applications/platform/mcp-gateway/external-secrets.yaml`) couvre 8 dépôts :
kube-ops, agent-harness, homelab-infra, Atlas, website, ha-config, mes-mots, Orilue.

Manquent par rapport au catalogue Atlas (état du 20/12/2026) : `content-factory` (privé), `homelab` (privé),
`dev-toolchain`, `terraform-provider-polyfin`, `terraform-provider-aiostreams` (publics, lisibles sans jeton
mais pas par ces outils). `factory-platform`, `home-ops` et `terraform-provider-mastrafactory` sont archivés.

Non modifié ici : ajouter un dépôt que l'installation ne couvre pas fait échouer la création du jeton, donc
casserait aussi Hermes Engineering. Geste de Paul : GitHub, Settings, Applications, `smadja-engineering-read`,
vérifier que l'installation couvre ces dépôts (ou « All repositories »). Ensuite, une PR d'une ligne par dépôt
dans `repositories` (et dans le test, `engineering: perimetre GitHub different`).

## Gestes de Paul

1. Clé : le fichier `~/.claude-worker/optio-mcp-read.key` (mode 600, 64 caractères hexadécimaux, sans saut de
   ligne) contient la clé dont le SHA-256 est dans `config.yaml`. La copier sans l'afficher
   (`pbcopy < ~/.claude-worker/optio-mcp-read.key`), la coller dans Optio, puis supprimer le fichier.
2. Optio, Settings, Connections : créer une connexion privée `passerelle-mcp-lecture`, par défaut, avec deux
   variables : `OPTIO_MCP_URL` = `http://mcp-gateway.mcp-gateway.svc.cluster.local:3000/optio/mcp` et
   `OPTIO_MCP_KEY` = la clé (secret). Si le formulaire de serveur MCP d'Optio accepte une URL et un
   en-tête `Authorization: Bearer`, l'utiliser à la place. Non vérifié : le rattachement n'est pas déclaratif.
3. Merger, laisser Argo CD synchroniser `mcp-gateway` et `optio`.

## Consigne proposée pour les tâches (non appliquée ici)

À ajouter dans la consigne de tâche (`docs/operations/optio-intake.md`, `scripts/optio/dispatch.sh`, par leurs
propriétaires) :

> Pour lire un autre dépôt SmadjaPaul ou un ticket Linear, utilise le MCP en lecture : `MCP_BRIDGE_URL=$OPTIO_MCP_URL MCP_BRIDGE_TOKEN_ENV=OPTIO_MCP_KEY python3 -I scripts/lib/mcp-http-bridge.py` (stdio), outils `get_file_contents`, `get_issue`, `list_comments` ; n'utilise pas `gh` pour les autres dépôts privés.

## Preuve (reste)

`NOT_TESTED` : lecture réelle depuis une tâche Optio d'un fichier d'un autre dépôt privé et d'un ticket Linear.
Aussi `NOT_TESTED` : `agentgateway --validate-only` sur la config (image non lancée sur le Mac) ; le champ
`keyHash` est celui de la documentation officielle de l'application, version 1.8.1 non vérifiée. Si Argo CD
signale une config invalide, la passerelle garde l'ancien pod (ConfigMap à hash) : retirer la route `optio`.

## Rotation et retour arrière

- Rotation : générer une nouvelle clé, remplacer `keyHash`, mettre à jour la connexion Optio.
- Retour arrière : retirer la route `optio`, la règle d'entrée de `mcp-gateway/network-policy.yaml` et la
  règle de sortie de `optio/networkpolicy.yaml`, puis la connexion Optio.
