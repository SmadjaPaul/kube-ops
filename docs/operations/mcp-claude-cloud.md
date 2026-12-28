# mcp-gateway : route `claude-cloud` (portail MCP Cloudflare)

## Conclusion

La route `/claude-cloud/mcp` donne une lecture du homelab aux sessions cloud de Claude, par un portail
Cloudflare Access. Elle est ouverte depuis le 22/12/2026 (empreinte réelle de la clé du portail).
Décision et mandat : D-2026-12-21-03 (journal homelab-infra). Ordre d'activation et preuves : runbook
`docs/operations/mcp-portal-claude-cloud-runbook.md` de homelab-infra. Niveau atteint : RUNTIME.

Preuve du 22/12/2026 vers 01:53 UTC, depuis une session claude.ai cloud, par la route complète (portail, tunnel,
passerelle, pod `mcp-gateway-7f4c48d584-5lbsn`) :

- 10 outils exposés : 2 Argo CD, 3 Optio, 5 RHDH ;
- une lecture réussie sur chacun des trois amonts ;
- `list_applications` sans `limit` refusé (« needs a limit between 1 and 10 »).

Depuis PLT-1075, la route sert aussi Postmill (D-2026-12-23-04) : 19 outils, les mêmes que pour Rakazo (effets dans
`rakazo-plt-985.md`) ; un post se crée en brouillon seulement.
`runContentPipeline` : après un délai dépassé (50 s sur cette route), ne pas relancer ; la génération continue et un
nouvel essai paie deux fois.
Les six outils ajoutés (`designerDesign`, `brandProfile`, `brandMemorySearch`, `campaignCreate`,
`campaignDashboard`, `runContentPipeline`) ne sont **pas prouvés en réel** : `NOT_TESTED` au niveau `RUNTIME`. Seuls le
contrat et le banc Postmill local et de CI les jouent. Preuve qui suivra, après fusion et synchronisation Argo CD : la
liste des outils lue par le portail (19 outils Postmill), un `brandProfile` réussi, puis au premier usage un visuel créé
par `designerDesign` (niveau `USER`).
`uploadFromUrlTool` n'est plus servi : outil non nécessaire, droits réduits au besoin. Les vidéos entrent dans la
médiathèque par `deposer_dans_postmill`, les images par `generateImageTool` ou par la page de Postmill.
`NOT_TESTED` au moment de PLT-1075 : liste des outils, session MCP de Postmill derrière une passerelle sans session, refus d'un type autre que `draft`.

Depuis PLT-1085, la route sert aussi l'atelier vidéo : 15 outils, lecture et préparation de brouillon, jamais `publier`
(liste dans `config.yaml`, accès dans `atelier-video-acces.md`). `NOT_TESTED` : appels réels par le portail.

Effets de ces 15 outils (code de l'image, content-factory `7feb7251`) :

| Outils | Effet |
|---|---|
| `lister_productions`, `lire_montage`, `lister_versions` | lecture de l'espace de Paul |
| `creer_production`, `monter`, `corriger`, `revenir_a` | nouvelle production ou nouvelle version ; une version existante n'est jamais modifiée |
| `importer` | copie un fichier du seul dossier de dépôt de Paul |
| `previsualiser`, `exporter` | rendu d'un fichier sur le volume de l'atelier |
| `creer_voix_off` | fichier audio de synthèse dans l'espace de Paul, calculé sur place ; trois demandes en cours au plus. Toute diffusion reprend le texte d'attribution rendu par l'outil |
| `poser_voix_off` | nouvelle version du montage avec cette voix |
| `lister_medias_postmill` | lecture des vidéos de la médiathèque Postmill : identifiant, nom, type ; aucune adresse |
| `importer_depuis_postmill` | copie une vidéo de la médiathèque dans la production ; l'appelant ne donne aucune adresse |
| `deposer_dans_postmill` | envoi d'un export dans la médiathèque Postmill (`/api/public/v1/upload`) ; aucune publication créée. Le fichier devient lisible sans connexion par qui a son lien exact (128 bits aléatoires, bucket non listable) : risque accepté par D-2026-12-23-03, donc jamais de vidéo confidentielle |

`lister_medias_postmill` et `importer_depuis_postmill` répondent « import depuis Postmill non activé » tant que
l'atelier n'a pas le réglage `CF_POSTMILL_MEDIAS` et la sortie réseau correspondante (kube-ops#3079).

Portée du jeton `APP_CONTENT_FACTORY_PAUL_TOKEN` : un espace, une délégation à durée limitée (`amorcer`), jamais fournis par
un argument. Il ne porte pas `publication.publish`. S'il fuyait, son détenteur joindrait aussi, depuis le réseau du cluster, les
quatre outils que seule la passerelle cache :

- `publier` : refusé par le serveur à tout agent, « décision humaine » (`test_l_agent_ne_met_jamais_en_file`,
  `test_amorcer_ne_delegue_pas_la_mise_en_file`) ;
- `preparer_publication`, `demander_approbation`, `etat_publication` : préparation ou lecture locale, sans envoi.

Approuver ou déléguer n'existe pas comme outil, et l'espace d'une autre personne est « inconnu »
(`test_chacun_son_espace_et_aucune_approbation`). Ces tests tournent dans la CI de content-factory. `atelier.sh` rejoue le point principal sur l'image déployée, sans la
passerelle : la délégation créée au démarrage n'admet pas `publication.publish` (`droits_atelier.py`), et un vrai appel de
`publier` avec ce jeton, sur une publication existante, est refusé.

Depuis le 23/12/2026, Argo CD passe de 2 à 6 outils de lecture : arbre des ressources, événements (application et
ressource), projet. `argocdBaseUrl` est refusé, aussi sur la route `engineering`, par précaution :
l'appelant ne choisit pas l'adresse jointe par le serveur. Sans la garde, le serveur refusait déjà une adresse sans
jeton enregistré (essai du 23/12/2026 par le portail, une seule adresse) ; aucune fuite de jeton constatée.
Restent exclus les journaux applicatifs (limite de D-2026-12-21-03) et les manifestes vivants (`get_resources`, `get_application_managed_resources`).

Preuve d'exécution du 23/12/2026, agentgateway 1.8.1 (image épinglée du déploiement), configuration de cette route et de
`engineering`, amonts factices. Écarts avec la production : clé de test, et JWT Authentik de `engineering` non simulé.

- `argocdBaseUrl` (adresse, vide ou nul) : refusé sur les deux routes, aucun appel n'atteint l'amont ;
- même appel sans la garde : il atteint l'amont, donc le test distingue les deux cas ;
- six outils Argo CD listés, les quatre nouveaux transmis ; journaux et manifestes vivants refusés ;
- schéma amont : les 11 outils du serveur déclarent `argocdBaseUrl` sous ce seul nom, à la racine des arguments.

En production (23/12/2026, 22:45 UTC, par le portail) : `argocdBaseUrl` refusé par la passerelle, `list_applications` répond.

`NOT_TESTED` : appel réel des quatre nouveaux outils par le portail.

`NOT_TESTED` : refus d'une mauvaise clé depuis un pod admis.

## Contrat

| Sujet | Valeur |
|---|---|
| Authentification | clé statique du portail, `keyHash` SHA-256 seul dans Git, mode `strict` ; l'identité de Paul est vérifiée avant, par Access |
| Outils | Argo CD (6), Optio (3), RHDH (5), lecture seulement ; `list_applications` exige `limit` de 1 à 10. Postmill (19) : lecture, génération, visuel du Designer, marque, campagne, brouillon seulement ; ni publication, ni suppression, ni approbation. Atelier vidéo (15) : lecture, montage, rendu, voix off, import depuis Postmill, dépôt dans la médiathèque Postmill |
| Réseau | entrée depuis les pods `cloudflared` du homelab, port 3000 ; aucun hostname public ; Service port 80 vers le même port |
| Identifiants amont | ceux en lecture déjà montés pour la route `engineering`, le jeton RHDH, la clé API de Postmill (`APP_POSTMILL_MCP_KEY`) et le jeton de l'atelier (`APP_CONTENT_FACTORY_PAUL_TOKEN`) |
| Listes vides | `prompts/list`, `resources/list` et `resources/templates/list` répondent une liste vide (voir ci-dessous) |

agentgateway 1.8.1 annonce toujours `prompts` et `resources`, même si aucun amont n'en a. La synchronisation du
portail échouait avec 0 outil (relevé le 22/12/2026). Déduction, non observée dans une trace du portail : il demande
`prompts/list` parce que `prompts` est annoncé, et la passerelle lui relaie l'erreur `-32601` d'un amont.
`failureMode: failOpen` ne suffit pas : si tous les amonts refusent, l'erreur
reste. Une transformation de la seule route `claude-cloud` remplace cette erreur par une liste vide.

GitHub et Linear sont absents : une session cloud a déjà ses propres accès.

## Ouvrir ou changer la clé

Une PR remplace les 64 zéros de `keyHash` par l'empreinte lue dans Doppler
(`MCP_PORTAL_CLAUDE_CLOUD_KEY_SHA256`). L'empreinte n'est pas une clé.

## Fermer

Remettre les 64 zéros. L'effet arrive à la réconciliation Argo CD ; vérifier que la passerelle a rechargé sa
configuration (un appel avec l'ancienne clé doit répondre `401`).

`NOT_TESTED` : refus réel de l'empreinte nulle.

## Route du runner sans humain (`/claude-runner/mcp`), fermée

PLT-943, D-2026-12-29-01 (proposée). Second portail `mcp-runner.smadja.dev`, jeton de service, runbook homelab-infra.
La route sert les seules lectures de `claude-cloud` (Argo CD, Optio, RHDH), par alias : ni Postmill, ni atelier. Elle est
fermée par une empreinte nulle. L'ouvrir : mettre la même empreinte `MCP_PORTAL_CLAUDE_CLOUD_KEY_SHA256`. `NOT_TESTED`.
