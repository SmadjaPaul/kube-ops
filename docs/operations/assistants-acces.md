# Ce que les assistants peuvent lire et changer

Point d'entrée unique. Le détail reste dans la page de chaque connexion. La liste exacte des routes et des outils est
[`config.yaml`](../../k8s/applications/platform/mcp-gateway/config.yaml) (`mcp-gateway`). Les textes montrés aux
personnes sont [`accueil.json`](../../k8s/applications/platform/mcp-gateway/accueil.json), la source (copie identique
dans `config.yaml`, comparée par le test de contrat). Les fiches `lecture` de
`accueil.json` disent à la personne comment relier et arrêter sa connexion, pour les applications qu'elles couvrent ;
pour les autres, voir la page de la colonne « Détail ».

Modèle cible et écarts à combler (Sure, TREK, Karakeep, écriture par défaut) : [assistants-modele-acces.md](assistants-modele-acces.md).

Accueil d'un proche, gestes à supprimer et scénario d'essai : [accueil-libre-service.md](accueil-libre-service.md).

## Chaîne

```text
personne -> assistant (Rakazo) -> Authentik (consentement, jeton de 5 min) -> mcp-gateway (outils, gardes) -> application
                                   revendications signées : sub, apps,           clé calculée ou clé tenue
                                   adresse selon la portée acceptée              par la passerelle
```

L'assistant ne reçoit jamais la clé d'une application. Il envoie à son fournisseur de modèle (MiniMax) ce qu'il lit.
Une route a son propre client OAuth. Un outil absent des règles est refusé.

## Connexions des proches (groupe `family`)

Adresses sous `https://mcp.smadja.dev`. Toutes les portées incluent `openid` et `offline_access`.

| Connexion (chemin) | Client Authentik | Portées en plus | Applications | Lecture ou écriture | Détail |
|---|---|---|---|---|---|
| « Mes applications » `/famille/demandes/mcp` | `mcp-famille-demandes` | `documents`, `actualites`, `recettes` | demandes à Paul, accueil, état, Paperless, Miniflux, Mealie | lecture ; seule écriture : créer une demande | [rakazo](rakazo-plt-985.md), [documents](documents-assistant.md), [actualités](actualites-assistant.md), [recettes](recettes-assistant.md) |
| « Modifier mes applications » `/modifier/mcp` | `mcp-modifier` | `documents`, `modifier_documents`, `modifier_actualites` | Paperless, Miniflux | écriture bornée, éteinte par défaut | [modifier](modifier-assistant.md) |
| « Mes photos » `/photos/mcp` | `mcp-photos` | `photos` | Immich | lecture, sans les images | [photos](photos-assistant.md) |
| « Mes voyages » `/voyages/mcp` | `mcp-voyages` | `voyages` | TREK | lecture et écriture jour par jour, sans suppression ni partage ; jeton calculé, rien à coller | [voyages](voyages-assistant.md) |
| « Mes albums » `/photos/albums/mcp` | `mcp-photos-albums` | `photos_albums` | Immich | créer un album | [photos](photos-assistant.md) |
| « Ma santé » `/sante/mcp` | `mcp-sante` | `sante` | SparkyFitness | lecture | [santé](sante-assistant.md) |
| « Mes fichiers » `/fichiers/mcp` | `mcp-fichiers` | `fichiers` | OpenCloud, dossier `Agent` | lecture (essai) | [fichiers](agent-fichiers.md) |
| Recettes `/recettes/mcp` | `mcp-recettes` | aucune | Mealie | lecture ; clé collée par la personne | [recettes](recettes-assistant.md) |
| Budget `/budget/mcp` | `mcp-budget` | aucune | Sure | lecture et écriture courante, sans suppression ; clé calculée, aucun geste | [budget](budget-assistant.md), [abonnements](vie-courante-assistant.md) |
| Favoris `/favoris/mcp` | `mcp-favoris` | aucune | Karakeep | lecture et écriture, sans suppression ni liste publique ; clé calculée | [modules](assistants-modules.md) |
| Tableaux `/tableaux/mcp` | `mcp-tableaux` | aucune | Grist | lecture ; ajouter et modifier des lignes ; clé calculée | [modules](assistants-modules.md) |
| Tâches `/taches/mcp` | `mcp-taches` | aucune | Vikunja | lecture et écriture, sans suppression ; clé calculée | [modules](assistants-modules.md), [vie courante](vie-courante-assistant.md) |
| Podcasts `/podcasts/mcp` | `mcp-podcasts` | `podcasts` | PinePods | lecture et écriture, sans suppression ; clé calculée | [modules](assistants-modules.md) |
| Livres `/livres/mcp` | `mcp-livres` | aucune | BookOrbit | lecture ; statut, note, position, collections (jamais publiques) ; clé calculée | [modules](assistants-modules.md) |
| Jeux `/jeux/mcp` | `mcp-jeux` | aucune | RomM | lecture ; état de jeu, favoris, collection ; clé calculée | [modules](assistants-modules.md) |
| Cuisine `/cuisine/mcp` | `mcp-cuisine` | `cuisine` | Mealie | recettes, menus, courses ; aucune suppression ; clé calculée | [modules](assistants-modules.md) |
| « Mes photos, édition » `/galerie/mcp` | `mcp-galerie` | `photos_edition` | Immich | favori, description, note, albums ; position des photos lue ; clé calculée | [photos](photos-assistant.md) |
| Musique `/musique/mcp` | `mcp-musique` | `musique` | Polyfin | playlists ; fermé tant que Polyfin n'autorise pas les applications de musique | [musique](assistants-musique.md) |
| Messagerie `/messagerie/mcp` | `mcp-messagerie` | aucune | Element | lecture ; clé collée par la personne | [Element et Postmill](assistants-element-postmill.md) |
| « Mon cap » `/orilue/mcp` | `mcp-orilue` | `orilue` | Orilue | lecture ; écriture, avec une carte d'accord seulement si la personne met `modifier` et `annuler` sur « Demander » ; aucune clé, jeton échangé, espace ouvert au premier appel | [orilue-mcp](orilue-mcp.md) |
| Brouillons `/brouillons/mcp` | `mcp-brouillons` | aucune | Postmill | brouillons seulement ; clé collée par la personne | [Element et Postmill](assistants-element-postmill.md) |

« Mes recommandations » (`recos`) et « Chasse aux fantômes » (`fantomes`) n'ont **aucun** accès d'assistant pour les proches : l'assistant peut seulement guider.

## Agents du propriétaire et de la plateforme

Routes `/paul-agent`, `/paul-claude-code`, `/paul-agent-postmill`, `/plateforme/rakazo`, `/engineering`,
`/maureen-agent`, et trois routes à clé fixe (`/optio`, `/claude-cloud`, `/claude-runner`). Elles tiennent des clés du propriétaire ou de la
plateforme. Aucun proche n'y entre : un client et un groupe par route. TREK ([voyages](voyages-assistant.md)) et
Karakeep sur `paul-agent` : lectures et écritures ordinaires, sans suppression, avec la clé calculée du sujet signé comme la route `favoris` ([rakazo](rakazo-plt-985.md)).

### Un seul MCP pour les agents techniques

`/plateforme/rakazo/mcp` sert Rakazo et les agents du Mac de Paul : Claude Code, Codex et Pi (D-2026-12-29-01). Mêmes
outils et mêmes gardes. Une seule écriture : créer un ticket Linear retenu pour Paul. Mémoire : `memoire_recall` seul.
Le client OAuth `mcp-plateforme-rakazo` est partagé : le couper coupe Rakazo et le Mac, et les journaux ne distinguent
pas l'agent. Les agents sans humain (Optio, sessions et runners cloud) gardent une route à clé.

**Admin IA (D-2026-12-29-02, PLT-705).** Les harnesses externes de l'admin IA (Claude Code, Codex, Pi) se connectent à
`/plateforme/admin-ia/mcp`, avec le client Authentik `mcp-plateforme-admin-ia` : le journal de la passerelle les distingue de
Rakazo par `aud`. Même lecture et mêmes gardes que Rakazo, plus trois écritures Optio : `optio_set_work_enabled` (pause ou
reprise d'une définition), `optio_run_work` (un lancement, sans paramètre de gabarit), `optio_control_run` (action `retry`
seule, sans `prompt`). Rakazo refuse ces trois outils. Noms et paramètres lus dans optio v0.30.0
(`apps/api/src/services/controller-mcp.ts`) : le préfixe `optio_` s'ajoute à chaque outil. `NOT_TESTED` : appel réel.
Les trois outils agissent sur toute définition ou tout run du workspace Optio : la passerelle ne peut pas borner la cible. L'écriture exige que la clé Optio ait le niveau `manage`, ce que ce dépôt ne peut pas vérifier.

Retour OAuth sur le Mac : `http://localhost:8461/callback`. Codex y ajoute un suffixe calculé sur l'adresse du MCP :
changer cette adresse change le suffixe à autoriser dans Authentik. Les trois agents reçoivent leur configuration de
`scripts/harness_install.py` (agent-harness). En LAN ou NetBird seulement. `NOT_TESTED` : connexion et appels réels.

## Clés calculées (une par personne, rien à coller)

La graine est un Secret de 48 caractères fait dans le cluster. La passerelle la lit par le store indiqué et calcule la
clé à partir d'une valeur **signée** par Authentik.

| Application | Graine (`*-assistant-seed`) | Store | Formule | Qui inscrit ou vérifie |
|---|---|---|---|---|
| Paperless | `paperless` | `k8s-paperless` | 40 premiers caractères de `sha256(graine:paperless:adresse)` | `agent_share` dans Paperless |
| Miniflux | `miniflux` | `k8s-miniflux` | `sha256(graine:miniflux:sujet)` | CronJob `miniflux-assistant` (10 min) |
| Mealie | `mealie` | `k8s-mealie` | `sha256(graine:mealie:adresse)` | rien d'inscrit : conteneur `assistant` du pod Mealie |
| SparkyFitness | `sparkyfitness` | `k8s-wellness` | `sfassistant_` + `sha256(graine:sparkyfitness:sujet)` | CronJob `sparkyfitness-assistant-keys` |
| Immich, lecture | `immich` | `k8s-immich` | `sha256(graine:immich:sujet)` | CronJob `immich-assistant` |
| Immich, album | `immich` | `k8s-immich` | `sha256(graine:immich-album:sujet)` | CronJob `immich-assistant` |
| TREK | `trek` | `k8s-trek` | `trekoa_` + `sha256(graine:trek:sujet)` | conteneur `cle-assistant` du pod TREK (60 s) |

OpenCloud n'a pas de clé : Authentik échange le jeton de la personne. Les clés calculées de Karakeep, Grist, Sure,
Vikunja, PinePods, BookOrbit, RomM et Polyfin sont décrites dans [assistants-enrolement.md](assistants-enrolement.md).
Les routes du propriétaire et de la plateforme gardent des clés fixes dans Doppler.

## Qui est exclu

| Application | Compte administrateur | Autre condition |
|---|---|---|
| Paperless | refusé (`superuser` ou `staff`) | application `paperless`, adresse unique et non modifiable ; le propriétaire n’est plus promu automatiquement, son compte se décoche une fois dans Paperless |
| Miniflux | refusé | application `miniflux`, portée `actualites` |
| SparkyFitness | refusé | pas de compte banni ni de partage familial reçu |
| Immich | accepté, mêmes deux clés | compte relié à Authentik |
| Mealie | accepté | portée `recettes`, compte placé dans un foyer autre que « Nouveaux » |
| TREK | accepté ; tout compte relié à Authentik, hors invités | connexion « Mes voyages » ajoutée par la personne ; elle s'est connectée une fois à TREK |
| OpenCloud | hors de `family`, refusé | portée `fichiers` |

Dans tous les cas, la personne doit s'être connectée une fois à l'application.

## Guider une personne

L'assistant lit, dans cet ordre : `list_mes_applications`, `get_mot_accueil` (méthode, sans le détail des lectures),
puis `get_guide_application`, qui rend le guide d'une application et, quand un accès existe, `lecture` (comment relier et
arrêter), `avant` (phrase de consentement) et pour Photos `liaison`. Il dit `avant` et attend un oui.

## Ajouter un accès

Obtenir l'accord du propriétaire. Fichiers, dans l'ordre ; les identités se fusionnent avant la route
([mcp-ajouter.md](mcp-ajouter.md)) :

1. Authentik : `blueprints/apps-mcp-gateway.yaml` (client, portée, consentement, liaison), inventaire des objets.
2. Application : graine, tâche d'inscription, store lisible par la passerelle, entrée réseau.
3. `mcp-gateway/` : `*-openapi.json`, `external-secrets.yaml`, `assistant-seed-slots.yaml`, `config.yaml` (cible,
   règles, gardes), `network-policy.yaml`.
4. `accueil.json` (`lecture`, `guides`) et sa copie dans `config.yaml`.
5. Cette page et la page de la connexion.
6. Tests : `tests/harness/mcp-gateway-contract-test.sh` (avec `AGENTGATEWAY_BIN`), les contrats Authentik
   (`tests/harness/authentik-*-test.sh`), le test de la tâche, puis `mise run check`.

Ajouter seulement une application connue (sans accès) : `accueil.json` (fiche, `besoins`, guide), `accueil-openapi.json`
(liste), la liste d'état de `config.yaml`, et la copie.

## Couper, tourner, fuite

| Portée | Geste | Effet |
|---|---|---|
| Une personne, côté assistant | elle supprime la connexion dans Rakazo | l'assistant n'utilise plus son jeton |
| Une personne, côté serveur | Authentik : supprimer consentement et jetons de renouvellement du client | 5 min au plus (jeton d'accès) |
| Une personne, côté application | retirer l'application (groupe), ou supprimer sa clé (Photos) | à la tâche suivante ou au jeton suivant |
| Une application, pour tous | PR qui retire la route ou la cible, et suspend la tâche | après synchronisation Argo |
| Rotation d'une graine | dans Git, renommer l'ExternalSecret **source** en `...--r2`, garder `target.name` | nouvelles clés ; voir la page |
| Fuite | couper d'abord, puis tourner, puis supprimer les clés dans l'application | voir la section de la page |

Supprimer le Secret d'une graine ne la recrée pas (`secrets-generated-runbook.md`). Retirer une connexion ne révoque pas
le jeton de renouvellement (30 jours).

## NOT_TESTED

Cette page est de niveau STATIC (lecture du dépôt). Les preuves RUNTIME datées sont dans la page de chaque connexion. Ne
pas en déduire qu'une connexion marche pour une personne : parcours dans Rakazo, libellés de l'interface, isolement
entre deux comptes réels et révocation se prouvent connexion par connexion.
