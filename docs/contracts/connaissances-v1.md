# Connaissances v1 — contrat du lot 1 (PLT-813)

Statut : STATIC **PASS**, CI **PASS** ; RECONCILED, RUNTIME et USER **NOT_TESTED** : ce lot pose le modèle sur
données fictives, il ne déploie rien (parcours RSS → Karakeep → Hermes, PLT-806).

## Modèle

Trois intentions (`regarder`, `apprendre`, `extraire`) et cinq états (`inbox`, `a_lire`, `a_assimiler`, `assimile`,
`references`) : dans Karakeep, une intention est une catégorie, un état est sa propre liste — le contrat le vérifie :
catégorie de même nom que l'intention, liste égale à l'état, jamais de liste partagée. Les flux de référence sont
dans `config/connaissances/` (`flux-reference.opml`, `flux-lists.yaml`, champ de filtre `url` et motif) ; les deux
décrivent les mêmes flux, chacun couvert par une règle de sa même intention et de son même type.

## Règles de capture

Les trois règles de `config/connaissances/modele.yaml` partagent leurs invariants (`&base`) : clé d'idempotence
`url+intention`, `on_replay: noop`, actions exactement `creer_signet_si_absent` et `ajouter_a_la_liste`,
`mark_read: false` (le marquage lu reste humain), `mass_import: false`, `deletes_human_additions: false`, scope
`signets_crees_par_la_regle`. Destination : Karakeep, catégorie de l'intention, liste d'un état — le contrat
refuse toute règle hors de ce cadre.

## Identités et egress

Une clé par service, jamais partagée, jamais en clair : le modèle ne porte que le nom de la clé
(`APP_MINIFLUX_API_TOKEN`, `APP_KARAKEEP_API_TOKEN`, `APP_HERMES_API_TOKEN`), en état `a_creer` — les valeurs
vivent dans Doppler (projet `apps`, config `prd`), le nom de la clé est celui de son service.

- `miniflux` : DNS, PostgreSQL, Authentik, HTTPS public ; plages privées, CGNAT, lien local et multicast refusés —
  `applique` (`k8s/applications/catalog/miniflux/networkpolicy.yaml`) ; le contrat lit ses `except` de manifeste.
- `karakeep` : même cible — `a_aligner` (`k8s/infrastructure/network/policies/applications/ai/karakeep/allow-karakeep-access.yaml`) ;
  sa politique Cilium autorise `toEntities: world` et `10.0.0.0/8:443`, alignement au lot 2 après vérification runtime.

## Refus de capture

Une URL est refusée si son schéma n'est pas `https`, si elle porte des identifiants, si son hôte est dans
`hosts_refused`, si un paramètre est dans `params_refused` (jeton, clé, signature…) ou si son adresse est dans
`cidr_refused` (RFC 1918, boucle locale, lien local dont l'IMDS, CGNAT, multicast). La fixture
`tests/fixtures/connaissances/flux-interdits.opml` porte un cas par motif, par plage et par hôte refusés.

## Plan de tests save API/UI

Le plan est écrit ici ; aucun scénario n'a été joué dans ce lot (T1 et T2 se distinguent par le chemin qui produit le signet, pas par le résultat attendu).

| # | Scénario | Chemin | Attendu | Niveau | Statut |
|---|---|---|---|---|---|
| T1 | API save - une entrée sélectionnée | API | un signet, catégorie de l'intention, liste de la règle (`inbox` pour `regarder` et `extraire`, `a_lire` pour `apprendre`) | RUNTIME | NOT_TESTED |
| T2 | UI save - une entrée sélectionnée | UI | le même signet, la même catégorie, la même liste | RUNTIME | NOT_TESTED |
| T3 | Rejeu de l'enregistrement (deux fois) | API | un seul signet, pas de doublon | RUNTIME | NOT_TESTED |
| T4 | Entrée enregistrée | UI Miniflux | l'entrée reste non lue : aucun marquage lu automatique | RUNTIME | NOT_TESTED |
| T5 | Ajout humain dans Karakeep | UI | l'ajout est intact après application des règles | RUNTIME | NOT_TESTED |
| T6 | URL privée ou porteuse d'un jeton | API | refus, aucun signet | RUNTIME | NOT_TESTED |
| T7 | Contrat statique (modèle, OPML, listes, règles, fixtures) | `bash tests/harness/connaissances-contract-test.sh` | vert | CI | PASS |

## Reste (lot 2)

1. Clés Doppler puis ExternalSecret ; chemin d'enregistrement (API ou UI) documenté, T1 à T6 joués.
2. Cilium de `karakeep` aligné sur l'egress ; hôtes `.invalid` remplacés par les flux réels.
