# Connaissances v1 — contrat du lot 1 (PLT-813)

Statut : STATIC **PASS**, CI **PASS** ; RECONCILED, RUNTIME et USER **NOT_TESTED** : ce lot pose le modèle sur
données fictives, il ne déploie rien. La CI verte prouve le contrat statique, jamais l'egress effectif :
l'egress de `karakeep` est `a_aligner`, il reste `non_prouve`.

## Modèle

Trois intentions (`regarder`, `apprendre`, `extraire`) et cinq états (`inbox`, `a_lire`, `a_assimiler`, `assimile`,
`references`) : dans Karakeep, une intention est une catégorie, un état est sa propre liste — le contrat le vérifie.
Les flux de référence (`config/connaissances/flux-reference.opml`, `flux-lists.yaml`, filtre sur le champ `url`)
décrivent les mêmes flux, chacun couvert par une règle de sa même intention et de son même type : un signet par
flux, clé d'idempotence `url+intention`, dans la catégorie de l'intention et la liste de l'état.

## Règles de capture

Les trois règles de `config/connaissances/modele.yaml` partagent leurs invariants (`&base`) : `on_replay: noop`,
actions exactement `creer_signet_si_absent` et `ajouter_a_la_liste`, `mark_read: false` (le marquage lu reste
humain), `mass_import: false`, `deletes_human_additions: false`, scope `signets_crees_par_la_regle`. Destination :
Karakeep, catégorie de l'intention, liste d'un état — le contrat refuse toute règle hors de ce cadre.

## Identités et egress

Une clé par service, par consommateur et par tenant, jamais partagée, jamais en clair : le modèle ne porte que le
nom de la clé (`APP_MINIFLUX_API_TOKEN`, `APP_KARAKEEP_API_TOKEN`), en état `a_creer` — les valeurs vivent dans
Doppler (projet `apps`, config `prd`), bornées à leurs scopes minimaux (lecture des flux pour Miniflux, signets et
listes pour Karakeep). Hermes n'a pas de clé API : son profil OAuth Authentik existe déjà
(`k8s/infrastructure/auth/authentik/extra/blueprints/apps-hermes-personal.yaml`, authorization_code + PKCE), le
contrat refuse toute clé `APP_HERMES_*`.
- `miniflux` : DNS, PostgreSQL, Authentik, HTTPS public ; plages privées, CGNAT, lien local et multicast refusés —
  `applique` (`k8s/applications/catalog/miniflux/networkpolicy.yaml`) ; le contrat lit ses `except` et vérifie
  qu'aucune règle `::/0` n'ouvre l'IPv6.
- `karakeep` : même cible — `a_aligner` (`k8s/infrastructure/network/policies/applications/ai/karakeep/allow-karakeep-access.yaml`) ;
  sa politique Cilium autorise `toEntities: world` et `10.0.0.0/8:443`, IPv6 comprise : alignement au lot 2.

## Refus de capture

Une URL est refusée si son schéma n'est pas `https`, si elle porte des identifiants, si son hôte est dans
`hosts_refused`, si un paramètre est dans `params_refused` (jeton, clé, signature…), si son nom est un suffixe
interne (`.local`, `.internal`) ou ne se résout pas, si son adresse est dans `cidr_refused` (RFC 1918, boucle locale,
lien local dont l'IMDS, CGNAT, multicast, et en IPv6 `::1/128`, `fc00::/7`, `fe80::/10`, `ff00::/8`), ou si une
redirection est suivie. Le refus est revérifié à la collecte, au chargement et à la capture ; il doit être prouvé
côté serveur (le collecteur) avant toute capture réelle (T8). La fixture
`tests/fixtures/connaissances/flux-interdits.opml` porte un cas par motif, par plage, par suffixe et par hôte refusés.

## Plan de tests save API/UI

| # | Scénario | Chemin | Attendu | Niveau | Statut |
|---|---|---|---|---|---|
| T1 | API save - une entrée sélectionnée | API | un signet, catégorie de l'intention, liste de la règle (`inbox` pour `regarder` et `extraire`, `a_lire` pour `apprendre`) | RUNTIME | NOT_TESTED |
| T2 | UI save - une entrée sélectionnée | UI | le même signet, la même catégorie, la même liste | RUNTIME | NOT_TESTED |
| T3 | Rejeu de l'enregistrement (deux fois) | API | un seul signet, pas de doublon | RUNTIME | NOT_TESTED |
| T4 | Entrée enregistrée | UI Miniflux | l'entrée reste non lue : aucun marquage lu automatique | RUNTIME | NOT_TESTED |
| T5 | Ajout humain dans Karakeep | UI | l'ajout est intact après application des règles | RUNTIME | NOT_TESTED |
| T6 | URL privée ou porteuse d'un jeton | API | refus, aucun signet | RUNTIME | NOT_TESTED |
| T7 | Contrat statique (modèle, OPML, listes, règles, fixtures) | `bash tests/harness/connaissances-contract-test.sh` | vert | CI | PASS |
| T8 | Refus IPv6, nom interne, redirection | API | refus côté serveur, aucun signet | RUNTIME | NOT_TESTED |

## Reste (lot 2)

1. Clés Doppler puis ExternalSecret ; chemin d'enregistrement (API ou UI) documenté, T1 à T6 joués.
2. Preuve du refus côté serveur avant toute capture réelle, puis T8 ; alignement de l'egress effectif de `karakeep`.
3. Alignement du modèle et de la recette sur PLT-801, PLT-814 et PLT-815 : leurs tickets n'ont pas pu être lus depuis ce pod (Linear inaccessible), l'alignement reste à confirmer par Paul. PLT-804 (Miniflux 2.3.6 épinglé) est respecté : les filtres gardent le champ `url` et son motif.
4. Cilium de `karakeep` aligné sur l'egress ; hôtes `.invalid` remplacés par les flux réels.
