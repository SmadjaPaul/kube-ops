# Connaissances v1 — contrat du lot 1 (PLT-813)

Statut : STATIC **PASS**, CI **PASS** ; RECONCILED, RUNTIME et USER **NOT_TESTED**
(ce lot pose le modèle sur données fictives, il ne déploie rien). Fait foi pour le
lot 1 du parcours navigateur/RSS → Karakeep → Hermes (PLT-806, tranche PLT-813).

## Modèle

Trois intentions (`regarder`, `apprendre`, `extraire`) et cinq états (`inbox`,
`a_lire`, `a_assimiler`, `assimile`, `references`). Dans Karakeep, une intention est
une catégorie, un état est une liste : les axes sont indépendants, un signet peut
être `apprendre` et `a_assimiler` en même temps. Les flux de référence sont
`config/connaissances/flux-reference.opml` (titres) et
`config/connaissances/flux-lists.yaml` (filtres RSS, YouTube et GitHub,
déterministes : un champ et un motif, toujours la même sélection).

## Règles de capture

Les trois règles de `config/connaissances/modele.yaml` partagent les mêmes
invariants (`&base` en YAML) : clé d'idempotence `url+intention` et `on_replay:
noop` (deux exécutions produisent un seul signet), actions limitées à
`creer_signet_si_absent` et `ajouter_a_la_liste`, `mark_read: false` (le marquage
lu reste un geste humain), `mass_import: false` (seule la sélection est
enregistrée), `deletes_human_additions: false` et scope `signets_crees_par_la_regle`.
Le contrat `tests/harness/connaissances-contract-test.sh` refuse toute règle hors
de ce cadre.

## Identités et egress

Une clé par service, jamais partagée, jamais en clair dans Git : le modèle ne porte
que le nom de la clé (`APP_MINIFLUX_API_TOKEN`, `APP_KARAKEEP_API_TOKEN`,
`APP_HERMES_API_TOKEN`), en état `a_creer` — les valeurs vivent dans Doppler
(projet `apps`, config `prd`), les clés sont créées au lot 2.

- `miniflux` : DNS, PostgreSQL, Authentik, HTTPS public ; plages privées, CGNAT,
  lien local et multicast refusés — `applique`
  (`k8s/applications/catalog/miniflux/networkpolicy.yaml`).
- `karakeep` : même cible — `a_aligner`
  (`k8s/infrastructure/network/policies/applications/ai/karakeep/allow-karakeep-access.yaml`).

`karakeep` est `a_aligner` : sa politique Cilium admet encore toutes les adresses
publiques ; l'alignement se fait au lot 2, après vérification runtime du scraping
(corriger cette politique change le comportement d'une application en service).

## Refus de capture

Une URL est refusée si son schéma n'est pas `https`, si elle porte des
identifiants, si son hôte est dans `hosts_refused`, si un paramètre est dans
`params_refused` (jeton, clé, signature…) ou si son adresse est dans `cidr_refused`
(RFC 1918, boucle locale, lien local dont l'IMDS, CGNAT, multicast). La fixture
`tests/fixtures/connaissances/flux-interdits.opml` prouve le refus.

## Plan de tests save API/UI

Le plan est écrit ici ; aucun de ces scénarios n'a été joué dans ce lot. T1 et T2
se distinguent par le chemin qui produit le signet, pas par le résultat attendu :
les deux doivent aboutir au même état, sur données fictives (hôtes `.invalid`).

| # | Scénario | Chemin | Attendu | Niveau | Statut |
|---|---|---|---|---|---|
| T1 | API save - une entrée sélectionnée | API | un signet, catégorie de l'intention, liste `inbox` | RUNTIME | NOT_TESTED |
| T2 | UI save - une entrée sélectionnée | UI | le même signet, la même catégorie, la même liste | RUNTIME | NOT_TESTED |
| T3 | Rejeu de l'enregistrement (deux fois) | API | un seul signet, pas de doublon | RUNTIME | NOT_TESTED |
| T4 | Entrée enregistrée | UI Miniflux | l'entrée reste non lue : aucun marquage lu automatique | RUNTIME | NOT_TESTED |
| T5 | Ajout humain dans Karakeep | UI | l'ajout est intact après application des règles | RUNTIME | NOT_TESTED |
| T6 | URL privée ou porteuse d'un jeton | API | refus, aucun signet | RUNTIME | NOT_TESTED |
| T7 | Contrat statique (modèle, OPML, listes, règles, fixtures) | `bash tests/harness/connaissances-contract-test.sh` | vert | CI | PASS |

## Reste (lot 2)

1. Créer les clés `APP_MINIFLUX_API_TOKEN`, `APP_KARAKEEP_API_TOKEN`,
   `APP_HERMES_API_TOKEN` dans Doppler et les distribuer par ExternalSecret.
2. Choisir et documenter le chemin d'enregistrement (API ou UI) et jouer T1 à T6.
3. Aligner la politique Cilium de `karakeep` sur l'egress déclaré.
4. Remplacer les hôtes `.invalid` par les flux réels, une fois le modèle validé.
