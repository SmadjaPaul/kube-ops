# Mergeur déterministe des PR factory (PLT-694)

État : écrit et testé hors ligne (STATIC). **Inactif.** Preuves serveur : NOT_TESTED.
Le script (kube-ops#2501) et la sonde (`factory-merge-probe.mjs`, PR séparée) doivent être sur `main` avant d'activer.

`scripts/optio/factory-merge.mjs`, CronJob `factory-merge` (`factory-review-control`), App `smadja-factory-merger`
(6107916), Secret `factory-merge-app`. `pi-merge.sh` reste désactivé : ne pas le réactiver.

## Ce qu'il merge

Dépôt kube-ops seul ; une PR par passage ; squash avec `sha` = tête jugée. Toutes les conditions, sinon refus :

- auteur `homelab-optio-factory[bot]`, branche `optio/`, du dépôt, base `main`, prête, sans conflit, sans `MANDAT` ;
- mandat : `docs/**/*.md` seulement (liste de `pi-merge.sh`), et `pr-scope-check.sh` du commit épinglé (400 lignes,
  15 fichiers, chemins réservés). Élargir ce mandat demande une PR relue ;
- `factory-review` : dernière exécution de l'App 6102460 sur la tête exacte, `success`, titre `factory-review: pass` ;
- les quatre checks de PLT-131 et tout check requis par les règles au vert ; aucun check en cours ou en échec ;
- aucune demande de changement non levée ; base à jour si une règle l'exige (aujourd'hui : non) ;
- protections vues par son propre jeton : verrou `update` présent et isolé, contournable par lui en mode
  `pull_request` ; **tout autre ruleset `current_user_can_bypass: never`** ; sinon il ne merge rien ;
- permissions de l'App inchangées. Seconde lecture complète juste avant le merge.

## Configuration des rulesets (remplace homelab-infra#925)

| Ruleset | Règles | Contournement |
|---|---|---|
| 27341423 (PLT-131) | PR, 4 checks Actions | aucun (inchangé) |
| 28969374 (PLT-768) | PR, `factory-review` App 6102460 | rôle admin, `pull_request` (inchangé) |
| nouveau (PLT-694) | `update` **seul** | rôle admin (5), App 6107916, App `kube-ops-revert-bot` (5854711) ; `pull_request` |

Le contournement vaut par ruleset : le mergeur et le revert bot passent le verrou, jamais les checks. Le worker,
sans contournement, ne peut plus merger ni écrire sur `main`. homelab-infra#925 doit devenir :

```hcl
bypass_actors {
  actor_id    = 5 # rôle admin
  actor_type  = "RepositoryRole"
  bypass_mode = "pull_request"
}
bypass_actors {
  actor_id    = 6107916 # smadja-factory-merger
  actor_type  = "Integration"
  bypass_mode = "pull_request"
}
bypass_actors {
  actor_id    = 5854711 # kube-ops-revert-bot
  actor_type  = "Integration"
  bypass_mode = "pull_request"
}
rules {
  update = true
}
```

Nom et description à corriger (« admin » seul est faux). Plan attendu : 1 création.

## Avant le verrou : fermer les voies détournées

1. `REVERT_BOT_PRIVATE_KEY` est un secret de dépôt : un workflow poussé sur une branche peut le lire, et
   `homelab-optio-factory` a Workflows en écriture. Le placer dans un environnement limité à `main`
   (`environment:` sur le job `revert` de `post-merge-verify.yaml`), supprimer le secret de dépôt.
2. Retirer Workflows à l'App `homelab-optio-factory`.
3. Confirmer que `ARC_DRIFT_TOKEN` (secret de dépôt) n'a que la lecture.
4. Revert bot : `post-merge-revert.sh` utilise l'auto-merge. Son passage à travers le verrou est NOT_PROVEN ; s'il
   reste bloqué, remplacer par un merge direct après checks verts, avant de garder le verrou.

## Preuves réelles avant activation

PR jetables, jamais mergées. Consigner le résultat dans PLT-694.

1. Après apply : `gh api repos/SmadjaPaul/kube-ops/rulesets/<id>` pour les trois rulesets (acteurs du tableau).
2. Worker (jeton d'une tâche Optio) sur une PR verte et approuvée : merge API refusé, `gh pr merge --auto` sans
   effet, `git push origin HEAD:main` refusé.
3. Mergeur : PR « SONDE PLT-694 … » prête, sans conflit et sans verdict, puis un Job tiré du CronJob avec la commande
   `node /work/kube-ops/scripts/optio/factory-merge-probe.mjs <numéro>` (`MERGE_COMMIT` épinglé). Attendu :
   `"result":"PASS"` (merge et écriture sur `main` refusés).
4. `dry-run` (jeton en lecture) : avant le verrou, `merge_lock_missing` ; après, aucun `merger_can_bypass` ;
   `refuse` sur une PR avec demande de changement, hors `docs/`, ou sans verdict ; `would_merge` sur une PR saine.
5. Revert bot : un revert de répétition merge à travers le verrou.
6. Positif : première PR docs d'Optio mergée par `smadja-factory-merger[bot]`, `merged_by` relevé.

## Activation et arrêt

Une PR par étape, merge par Paul (`k8s/optional/factory-review/` est réservé) :

1. `MERGE_COMMIT` = commit de `main` qui porte le script, `FACTORY_MERGE: dry-run`, `suspend: false`.
2. Après les preuves 1 à 5 : `FACTORY_MERGE: enabled`.

Arrêt : `suspend: true`. Retour complet : désactiver aussi le ruleset `update` (le worker pourra de nouveau merger
une PR verte et approuvée). Journal : une ligne JSON par PR (`decision`, `reasons`).
