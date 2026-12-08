# Connaissances v1 — contrat du lot 1 (PLT-813)

Statut : STATIC **PASS**, CI **PASS** pour le contrat statique ; RECONCILED, RUNTIME et USER **NOT_TESTED** : ce lot
pose un contrat déclaratif sur données fictives, il n'applique rien et la capture réelle reste **non qualifiée**.

## Modèle, règles et flux de référence

Trois intentions (`regarder`, `apprendre`, `extraire`), cinq états (`inbox`, `a_lire`, `a_assimiler`, `assimile`,
`references`) : dans Karakeep, une intention est une catégorie, un état est sa propre liste. Les flux de référence
(`flux-reference.opml`, `flux-lists.yaml`, filtre sur le champ `url`) décrivent les mêmes flux, chacun couvert par une
règle unique de sa même intention et de son même type : un signet par flux, clé d'idempotence `url+intention`. Les
trois règles partagent leurs invariants (`&base`) : `on_replay: noop`, actions exactement `creer_signet_si_absent` et
`ajouter_a_la_liste`, `mark_read: false` (le marquage lu reste humain), `mass_import: false`,
`deletes_human_additions: false`, scope `signets_crees_par_la_regle`. La capture passe par l'**intégration native**
Miniflux vers Karakeep : aucun jeton API n'est créé dans ce lot, et Hermes garde son profil OAuth Authentik existant
(`apps-hermes-personal.yaml`, authorization_code + PKCE) — aucun jeton `APP_HERMES_API_TOKEN`.

## Ce que ce lot ne couvre pas

La protection d'URL (CIDR, DNS, redirections) n'est pas dans ce lot : elle appartient à l'egress ou au serveur, et
reste **non qualifiée**. Elle est notée comme reste à faire, sans être annoncée ici.

**Reste (lot 2)** : protection d'URL côté egress ou côté serveur (CIDR, DNS, redirections) et sa preuve ; exclusion du
namespace `miniflux` de la politique clusterwide `clusterwide-dns-kubeapi`, qui ouvre `10.0.0.0/8` vers ce namespace ;
alignement du modèle et de la recette sur PLT-801, PLT-814 et PLT-815 (à confirmer par Paul) ; PLT-804 (Miniflux
2.3.6 épinglé) respecté : les filtres gardent `url` et son motif ; hôtes `.invalid` remplacés par les flux réels ; un
collecteur propre seulement si l'intégration native ne suffit pas.

## Plan de tests save API/UI

| # | Scénario | Chemin | Attendu | Niveau | Statut |
|---|---|---|---|---|---|
| T1 | API save - une entrée sélectionnée | API | un signet, catégorie de l'intention, liste de la règle (`inbox` pour `regarder` et `extraire`, `a_lire` pour `apprendre`) | RUNTIME | NOT_TESTED |
| T2 | UI save - une entrée sélectionnée | UI | le même signet, la même catégorie, la même liste | RUNTIME | NOT_TESTED |
| T3 | Rejeu de l'enregistrement (deux fois) | API | un seul signet, pas de doublon | RUNTIME | NOT_TESTED |
| T4 | Entrée enregistrée | UI Miniflux | l'entrée reste non lue : aucun marquage lu automatique | RUNTIME | NOT_TESTED |
| T5 | Ajout humain dans Karakeep | UI | l'ajout est intact après application des règles | RUNTIME | NOT_TESTED |
| T6 | Contrat statique (modèle, OPML, listes, règles) | `bash tests/harness/connaissances-contract-test.sh` | vert | CI | PASS |
