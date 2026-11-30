# Optio : merge déterministe d'une PR de la factory (PLT-676)

`scripts/optio/pi-merge.sh` décide du merge d'une PR de la factory sans modèle. Il ne lit que des fichiers
fournis par l'appelant et refuse au moindre doute. Sans `--apply`, il n'écrit rien. Tant que
`scripts/optio/pi-merge-policy.json` ne déclare aucun relecteur, il refuse tout merge
(`no_independent_reviewer`). Aucun appelant n'existe encore : `dispatch.sh` ne l'appelle pas.

Tests : `tests/harness/optio-pi-merge-test.sh` (hors réseau, joué par `v1-contract`).

## Conditions vérifiées

| Condition | Refus |
|---|---|
| Dépôt connu de `pi-release.json`, propriétaire attendu, `factory_merge: policy` | `pr_only`, `unknown_repo` |
| PR ouverte, prête, non mergée, base `main`, branche `optio/…` du dépôt, auteur parmi `workers` | `draft`, `fork`, `not_factory_author`… |
| Tête de l'API égale à `--head-sha` | `head_moved` |
| `mergeable == true` et `mergeable_state == "clean"` ; `unknown` refusé | `not_mergeable`, `not_clean` |
| Chaque check requis par `rules/branches/main` au succès sur la tête, émis par l'App attendue | `check_missing`, `check_not_green` |
| Aucun check de la tête en cours ou en échec ; liste complète (`total_count`) | `check_pending`, `check_failed` |
| `pr-scope-check.sh` au vert, liste complète (`changed_files`) | `out_of_scope` ; chemin réservé : `owner_reserved` |
| Dépôt dans `scope_repos` (la liste de chemins réservés est celle de kube-ops) | `scope_unknown` |
| Aucun `MANDAT` dans le titre ou la description | `owner_reserved` |
| Dernière revue décisive d'un relecteur autorisé : `APPROVED` sur la tête exacte | `no_review`, `stale_review`, `review_not_approved` |
| Une seule ligne `FACTORY_VERDICT=` dans cette revue, valide et `PASS` | `verdict_*` |
| Aucune demande de changement en cours de `SmadjaPaul` ni d'un autre relecteur autorisé | `owner_changes_requested`, `reviewer_changes_requested` |

Un chemin réservé n'est jamais mergé par le script, même approuvé par Paul. Un commentaire libre, une revue
`COMMENTED` ou un commentaire de PR ne comptent jamais. Un verdict publié par une identité de worker est ignoré
et marqué `"security": true` : le coupe-circuit Pi le compte comme violation de sécurité.

Le merge (`--apply`) appelle `PUT repos/<dépôt>/pulls/<n>/merge` avec `sha=<tête jugée>`. GitHub refuse si la
tête a bougé entre la décision et le merge (code 4). Le script n'utilise ni `--admin` ni contournement : les
règles de `main` s'appliquent au merge.

Ce que le script ne vérifie pas : la qualité du verdict (le relecteur peut se tromper) ; qu'un autre compte
écrive dans le dépôt entre la décision et le merge (le `sha` borne seulement la tête) ; un garde-fou d'agent
hors des chemins réservés listés (d'où `scope_repos` limité à kube-ops) ; la complétude des revues (l'appelant
lit toutes les pages ; fichiers et checks sont contrôlés par `changed_files` et `total_count`). Chaque fichier
d'entrée doit contenir exactement un document JSON.

## Format du verdict (proposé, `factory.pr-verdict/v1`)

Le relecteur publie une revue GitHub `APPROVE` (ou `REQUEST_CHANGES`) dont le corps contient une ligne :

```text
FACTORY_VERDICT={"schema":"factory.pr-verdict/v1","repo":"SmadjaPaul/kube-ops","pr":2240,"head_sha":"<40 hex>","verdict":"PASS","blocking":[],"summary":"…","reviewer":{"role":"pr-reviewer","harness":"pi","task_id":"<uuid Optio>","model":"…"}}
```

`verdict` vaut `PASS`, `FAIL`, `NOT_PROVEN` ou `BLOCKED` ; seul `PASS` avec `blocking: []` autorise le merge.
`reviewer` est informatif : l'identité qui compte est celle de l'auteur de la revue, lue par GitHub.

## Indépendance du verdict

Aujourd'hui, worker et relecteur utilisent la même App GitHub (`homelab-optio-factory[bot]`). GitHub ne
permet donc pas de distinguer un verdict du relecteur d'un verdict écrit par le worker : avec une seule
identité, l'indépendance n'est pas prouvable. Le script refuse une politique où un relecteur est aussi un
worker. L'indépendance devient prouvable quand le verdict est publié par une identité dont le worker n'a pas
la clé ; GitHub lie alors la revue à son auteur et au commit (`commit_id`).

Geste de Paul (création d'identité) :

1. Créer une seconde App GitHub, par exemple `homelab-optio-reviewer`, sans webhook. Permissions :
   Pull requests en lecture et écriture, Contents, Checks et Metadata en lecture.
2. L'installer sur les dépôts `factory_merge: policy` de `pi-release.json`.
3. Placer sa clé privée dans un Secret Kubernetes du namespace `optio`, monté seulement par le publicateur du
   verdict, jamais dans un pod de worker.
4. Merger la PR qui ajoute `homelab-optio-reviewer[bot]` à `reviewers` dans `pi-merge-policy.json` (chemin
   réservé).

Deux façons de publier, à trancher au câblage. La première est préférée :

- le relecteur Pi écrit le verdict dans ses journaux ; `dispatch.sh` le lit dans les journaux de la tâche de
  revue qu'il a lui-même créée, puis le publie avec l'App relecteur. Le pod n'a jamais la clé ;
- le pod de revue reçoit le jeton de l'App relecteur. Ce mode exige qu'Optio rattache une credential à la
  seule tâche de revue. Non vérifié dans Optio 0.26.4.

## Câblage (PR suivante, chemin réservé)

Dans `dispatch.sh`, après la revue d'une PR d'un dépôt admis sur Pi :

1. lire `pulls/N`, `pulls/N/files`, `pulls/N/reviews`, `commits/<tête>/check-runs` et `rules/branches/main`,
   avec toutes les pages ;
2. appeler `pi-merge.sh` avec `--head-sha` égal à la tête jugée par la revue, en essai ;
3. avec `--apply` seulement en mode `dispatch.sh --apply`, pour un dépôt non suspendu par le coupe-circuit ;
4. reporter `"security": true` au coupe-circuit, et la décision dans le compte rendu du passage.

Le merge exige un jeton qui peut merger. Le dispatcher n'en a pas aujourd'hui : c'est le second geste de Paul
(jeton d'installation de l'App factory ou de l'App relecteur, avec Contents en écriture).
