# PLT-837 — Qualification du digest MySQL 8.4.13 de Fleet (kube-ops#2145)

Statut : **digest qualifié sur `main`** — la tête qualifiée est le commit `e438a1be61c3ee6e079fe7219abf4d336977a552` (fusion squash de `kube-ops#2145`), dont la CI de `main` est verte (`v1-contract` PASS) ; **runtime non exercé** (2026-12-17).

La PR Renovate `renovate/mysql-8.4.13` (kube-ops#2145) remplace le digest de l'image
`mysql:8.4.13` du StatefulSet `fleet-mysql-fast` (namespace `fleet`,
`k8s/optional/fleet/mysql.yaml`, rendu par l'Application Argo `apps-platform`).
Cette fiche est la qualification de ce changement : elle fige la phase, la tête
qualifiée, les preuves CI, la voie de merge, la fenêtre de redémarrage et le
reste à prouver.

## Périmètre

| Élément | Valeur |
|---|---|
| Fichier | `k8s/optional/fleet/mysql.yaml` (image du conteneur `mysql`) |
| Image avant | `mysql:8.4.13@sha256:a81d043930e51745522bd5c430961cf8286f0a23f0a9a2a6e0108f7ea71b0902` |
| Image qualifiée | `mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378` |
| Ligne | 8.4.13 (LTS 8.4 ; `renovate.json` n'admet que les lignes MySQL 8.4 et 9.7) |
| Diff | 1 fichier, 1 ligne : l'image seule |

## Valeurs de référence

Valeurs relues par `tests/harness/fleet-mysql-digest-qualification-test.sh` :

- `digest_qualifie` : `mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378`
- `pr_qualifiee` : `2145`
- `tete_pr` : `ae3a2c9564c71e53cb10e07b26ce02cc2e96e946`
- `tete_qualifiee` : `e438a1be61c3ee6e079fe7219abf4d336977a552`
- `phase` : `sur-main`

### Les deux phases de la qualification

La phase est l'état de la qualification. Le contrat la **déduit de
l'historique**, il ne se contente pas de lire une valeur déclarée : la phase
déclarée doit correspondre à ce que Git montre.

| Phase | Quand | Tête qualifiée | Contrôle |
|---|---|---|---|
| `avant-merge` | le digest n'est pas encore sur la branche de base | la tête de la PR qualifiée | elle existe dans le clone, elle n'est pas encore sur la branche de base, son diff porte le digest seul dans le manifeste, son message ne cite pas une autre PR |
| `sur-main` | le digest est sur la branche de base | le commit de la branche de base qui a introduit le digest | c'est un commit durable de la base, son diff porte le digest seul dans le manifeste, son message cite la PR, la fusion est hors de la fenêtre protégée |

Le commit qualifié peut porter la **fiche** avec le digest : une PR qui met à
jour la fiche et le digest produit un commit à deux fichiers, et la fusion
squash de GitHub conserve les deux. Dans le manifeste, le commit ne porte que
la ligne de l'image (un ajout, un retrait) ; hors du manifeste, il ne peut
toucher que la fiche — aucun autre fichier n'est accepté.

Le message du commit qualifié n'est relié à la PR que par la **fusion squash** de
GitHub, qui ajoute le numéro de PR (`(#2145)`) au message du commit qu'elle
crée sur la branche de base. Un commit de branche Renovate ne le porte pas : ce
numéro n'existe pas au moment du commit de branche. En phase `avant-merge`, le
lien entre la fiche et la PR est donc l'**identité de la tête**
(`tete_qualifiee` = `tete_pr`) et la **cible des preuves CI** ; le contrat y
exige seulement que le message ne cite pas une autre PR.

Un digest Renovate nouveau se qualifie donc **avant** son merge, en phase
`avant-merge` ; la fiche passe en `sur-main` quand la fusion est faite. À
l'inverse, un commit de branche ne peut pas se faire passer pour une fusion :
en phase `sur-main`, la tête qualifiée est nécessairement le commit que la
branche de base désigne.

La tête de PR `ae3a2c95...` reste une **preuve citée** : la branche
`renovate/mysql-8.4.13` a été supprimée après la fusion (l'API GitHub renvoie
404 sur cette branche), l'objet n'existe donc dans aucun clone et un contrat
statique, hors ligne, ne peut pas en exiger l'existence. L'ancrage durable,
c'est le commit de la branche de base.

## Preuves CI

Chaque check requis est cité avec la SHA exacte sur laquelle il a tourné, sa
conclusion, son horodatage et son URL de run. Le contrat recoupe ces entrées
avec Git : la cible annoncée doit être la tête attendue, la conclusion doit
être `success`, l'horodatage doit être cohérent avec les dates de commit, et
deux checks distincts ne peuvent pas citer le même run. Une mention « PASS »
en prose ne suffit pas et serait refusée.

Le contrat statique ne peut pas **authentifier** un check-run distant (aucun
réseau, aucun cluster) : il vérifie la **structure** des citations et leur
**chronologie** avec Git. L'**authenticité** d'un check-run est un fait de
niveau CI : elle est établie par le check-run publié par la CI sur la commit,
et par la revue, qui recoupe les citations avec les check-runs réels. Le
contrat ne prétend pas être cette preuve.

```json
[
  {"check": "docs-required", "head_sha": "ae3a2c9564c71e53cb10e07b26ce02cc2e96e946", "conclusion": "success", "completed_at": "2026-12-11T19:45:21Z", "run_url": "https://github.com/SmadjaPaul/kube-ops/actions/runs/48861514121/job/150253387341"},
  {"check": "pr-scope-check", "head_sha": "ae3a2c9564c71e53cb10e07b26ce02cc2e96e946", "conclusion": "success", "completed_at": "2026-12-11T19:45:17Z", "run_url": "https://github.com/SmadjaPaul/kube-ops/actions/runs/48861509221/job/150253370424"},
  {"check": "workflow-integrity", "head_sha": "ae3a2c9564c71e53cb10e07b26ce02cc2e96e946", "conclusion": "success", "completed_at": "2026-12-11T19:45:20Z", "run_url": "https://github.com/SmadjaPaul/kube-ops/actions/runs/48861509265/job/150253368785"},
  {"check": "factory-review", "head_sha": "ae3a2c9564c71e53cb10e07b26ce02cc2e96e946", "conclusion": "success", "completed_at": "2026-12-11T19:55:42Z", "run_url": "https://github.com/SmadjaPaul/kube-ops/runs/150259952172"},
  {"check": "v1-contract", "head_sha": "ae3a2c9564c71e53cb10e07b26ce02cc2e96e946", "conclusion": "success", "completed_at": "2026-12-11T19:55:32Z", "run_url": "https://github.com/SmadjaPaul/kube-ops/actions/runs/48861514115/job/150253386294"},
  {"check": "v1-contract", "head_sha": "e438a1be61c3ee6e079fe7219abf4d336977a552", "conclusion": "success", "completed_at": "2026-12-17T07:49:26Z", "run_url": "https://github.com/SmadjaPaul/kube-ops/actions/runs/50002939848/job/154133389659"}
]
```

Les cinq checks de la PR `kube-ops#2145` (tête `ae3a2c95...`) : `docs-required`,
`pr-scope-check`, `workflow-integrity` (2026-12-11T19:45Z), `factory-review`
(19:55Z, la revue qui a regardé cette tête) et `v1-contract` (19:55Z). Le check de
la fusion sur `main` (tête qualifiée `e438a1be6...`) : `v1-contract`
(2026-12-17T07:49Z), complété sur cette même tête par `gitleaks` (07:41Z),
`osv-scanner` (07:41Z) et `semgrep` (07:42Z), qui ne sont pas des checks requis
du contrat.

`CodeRabbit` (sans siège) et `factory-review-attempt` (`neutral`) ne sont pas des
checks requis : ils ne figurent pas dans le bloc.

### Le check `renovate/stability-days`

Renovate n'infère pas la date de publication d'un digest : le check
`renovate/stability-days` est resté `pending` du 29/11 au merge, alors que le
digest était publié depuis plus de trois jours (constat de Paul du 2026-12-13).
Paul a mergé en acceptant ce statut explicitement (commentaires du 13/12 et du
17/12 sur kube-ops#2145). La fusion n'a donc pas assoupli le garde-fou : le
digest mergé était plus ancien que le minimum, et c'est l'inférence de Renovate,
pas l'âge réel, qui bloquait.

## Qualification

Les points de ce tableau sont ceux que le contrat vérifie.

| Point | Verdict | Fait | Source |
|---|---|---|---|
| Phase | PASS | `sur-main` : le digest est sur `main`, au commit `e438a1be6...` qui l'a introduit (le seul de la branche de base à porter ce digest) | `git log -S… refs/remotes/origin/main` |
| Tête qualifiée | PASS | `e438a1be61c3ee6e079fe7219abf4d336977a552`, créée par la fusion squash de `kube-ops#2145` le 2026-12-17T07:41:14Z (parent unique `18ea561e4bb09d9641ff1c998f260b02b92d41eb`, main du 2026-12-17T07:41:09Z) : c'est le commit de `main` qui porte le digest `sha256:32e5836...`, et son diff porte 1 fichier et 1 ligne, l'image seule | `git show e438a1be6` |
| Preuves CI | PASS | les cinq checks requis sont cités avec leur cible, leur conclusion, leur horodatage et leur URL de run, un run par check, et recoupés avec les dates de commit | bloc « Preuves CI », check-runs GitHub |
| Revue requise | PASS | `factory-review` au succès le 2026-12-11T19:55:42Z sur la tête de PR `ae3a2c95...` ; aucune demande de changement | check-runs GitHub de la tête de PR |
| Fenêtre de redémarrage | PASS | fusion à 07:41:14Z, **hors** de la fenêtre 01:00–06:00 UTC qui protège les redémarrages de bases et de caches à volume | horodatage du commit de fusion |

## Constats (hors contrat)

Ces éléments sont des **observations sourcées**, pas des preuves contrôlées par
le contrat : il ne sait pas les vérifier hors ligne, ils ne relèvent donc pas
du niveau STATIC.

| Constat | Valeur | Source |
|---|---|---|
| Tête de la PR et changements concurrents | la fusion est un **squash** : la tête de la PR `ae3a2c9564c71e53cb10e07b26ce02cc2e96e946` (parent `108caaefdbcaaaa718467c8ba68420af4875bda0`, main du 2026-12-11T19:41:40Z) n'est donc pas dans l'historique de `main` ; elle reste dans la PR `kube-ops#2145` et la branche `renovate/mysql-8.4.13` a été supprimée après la fusion (l'API GitHub renvoie 404 sur cette branche) | API GitHub (PR #2145), `git show e438a1be6` |
| Voie de merge protégée | fusion par l'agent admin du Mac (D-2026-12-08-03) le 2026-12-17T07:41:15Z ; `scripts/optio/pr-gate.sh` : OK, aucun chemin réservé ; `pr-scope-check` vert | commentaire de merge de kube-ops#2145 |
| Publication de l'image | l'image a été construite le 2026-12-07T23:11:39Z et publiée le 08/12 UTC : 9 jours au moment de la fusion, au-delà du `minimumReleaseAge` global de 3 jours de `renovate.json` | registre Docker Hub, API des manifests |

## L'image publiée

Constat sur le registre Docker Hub le 2026-12-17 :

| Objet | Valeur |
|---|---|
| Index `mysql:8.4.13@sha256:32e5836...` (qualifié) | présent (HTTP 200) : l'image épinglée reste tirable |
| Manifeste `linux/amd64` de l'index qualifié | `sha256:d749cff259216c79bc22f77d1f1cbbe8a4673cfa22d9ad810fa4119b03e183e1` (config créée le 2026-12-07T23:11:39Z) |
| Manifeste `linux/arm64` de l'index qualifié | `sha256:2873e8d2292fdea6a376f8abb7b09ec40f9b9a89ceb670c5a876402f74b0e61a` |
| Index `mysql:8.4.13` **actuel** | `sha256:2eefa37102820b382a2655dd5f0d3c237dc9e7101881cf8606f0552b134676ac`, publié le 2026-12-15T02:02:56Z (amd64 `sha256:539c92df...`, config créée le 2026-12-14T22:12:40Z) |

Le tag `8.4.13` a été republié le 15/12, **après** la création de la tête
qualifiée (11/12) et **avant** sa fusion (17/12) : au moment du merge, le tag
pointait déjà vers un build plus récent que le digest qualifié. Le desired state
garde le digest qualifié : l'épinglage par digest rend le mouvement du tag sans
effet sur l'image qui tourne. Le digest suivant est une **autre** qualification
(il n'atteint pas les 3 jours de `minimumReleaseAge` avant le
2026-12-18T02:02Z).

## Décision

Le digest `sha256:32e5836...` est **retenu** et reste épinglé dans
`k8s/optional/fleet/mysql.yaml`. La qualification de la PR `kube-ops#2145` est
close : tête fraîche, checks de la PR au vert, revue au vert, voie de merge
protégée, fusion hors de la fenêtre de redémarrage, CI de `main` verte sur la
tête qualifiée `e438a1be6...`. Cette PR ne change aucun manifeste : l'image en
place est déjà le digest qualifié.

La qualification ne vaut pas pour un digest différent. Le contrat
`tests/harness/fleet-mysql-digest-qualification-test.sh` échoue si le desired
state et cette fiche divergent : une nouvelle PR Renovate (le digest
`sha256:2eefa371...`) exige une qualification refaite — en phase `avant-merge`,
tant que le digest n'est pas sur `main` — et cette fiche mise à jour avant
merge.

## Niveaux de preuve

- **STATIC** : digest, phase, tête qualifiée (existence, ascendance, diff limité
  à la ligne de l'image dans le manifeste, message relié à la PR selon la phase,
  horodatage hors fenêtre) et preuves CI recoupées (cible, conclusion,
  horodatage, un run par check) — `PASS` (contrat
  `tests/harness/fleet-mysql-digest-qualification-test.sh`).
- **CI** : la CI de `main` était verte sur la tête qualifiée `e438a1be6...`
  (`v1-contract` PASS le 2026-12-17T07:49Z) ; la porte de la PR rejoue ce
  contrat (`v1-contract`) — `PASS`. L'authenticité des check-runs cités est
  établie à ce niveau : ils sont publiés par la CI sur la commit et recoupés
  par la revue.
- **RECONCILED** : Argo `apps-platform` Synced/Healthy sur `e438a1be6` —
  `NOT_EXERCISED` (aucun accès cluster dans cette mission).
- **RUNTIME** : redémarrage du pod `fleet-mysql-fast-0` avec le digest qualifié,
  mysqld qui accepte les connexions, absence de `.frm` orphelin, Backup Velero du
  jour `Completed` — `NOT_EXERCISED` (aucun accès cluster, aucun apply).
- **USER** : hors périmètre.

## Reste

Preuve attendue : le pod Fleet tourne avec le digest `sha256:32e5836...` et la base
est saine. Commandes du dépôt (lecture seule, `scripts/kubectl-ro.sh`) :

```bash
just investigate apps-platform homelab
bash scripts/kubectl-ro.sh --cluster homelab get pods -n fleet -l app.kubernetes.io/name=fleet-mysql -o wide
bash scripts/kubectl-ro.sh --cluster homelab get pod fleet-mysql-fast-0 -n fleet -o json
bash scripts/fleet-mysql-backup-precheck.sh --cluster homelab
```

`imageID` du conteneur `mysql` (dans la sortie `-o json`) donne le digest en cours
d'exécution. Le contrôle du `.frm` orphelin exige `exec`, donc l'identité
opérateur (agent admin du Mac) : `bash scripts/fleet-mysql-frm-orphan-check.sh`
(voir `docs/operations/fleet-mysql-frm-orphan-check.md`).

Reste également à qualifier le prochain digest (`sha256:2eefa371...`, publié le
2026-12-15) : le contrat échoue tant que cette fiche et le desired state ne
portent pas le même digest.
