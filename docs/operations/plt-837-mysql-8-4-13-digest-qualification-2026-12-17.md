# PLT-837 — Qualification du digest MySQL 8.4.13 de Fleet (kube-ops#2145)

Statut : **desired state qualifié (STATIC + CI) ; runtime non exercé** (2026-12-17).

La PR Renovate `renovate/mysql-8.4.13` (kube-ops#2145) remplace le digest de l'image
`mysql:8.4.13` du StatefulSet `fleet-mysql-fast` (namespace `fleet`,
`k8s/optional/fleet/mysql.yaml`, rendu par l'Application Argo `apps-platform`).
Cette fiche est la qualification de ce changement : elle fige la tête qualifiée,
les checks à tête exacte, la voie de merge, la fenêtre de redémarrage et le
reste à prouver.

## Périmètre

| Élément | Valeur |
|---|---|
| Fichier | `k8s/optional/fleet/mysql.yaml` (image du conteneur `mysql`) |
| Image avant | `mysql:8.4.13@sha256:a81d043930e51745522bd5c430961cf8286f0a23f0a9a2a6e0108f7ea71b0902` |
| Image qualifiée | `mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378` |
| Ligne | 8.4.13 (LTS 8.4 ; `renovate.json` n'admet que les lignes MySQL 8.4 et 9.7) |
| Diff | 1 fichier, 1 ligne : l'image seule |

Valeurs de référence de la qualification, relues par
`tests/harness/fleet-mysql-digest-qualification-test.sh` :

- `digest_qualifie` : `mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378`
- `tete_qualifiee` : `ae3a2c9564c71e53cb10e07b26ce02cc2e96e946`
- `commit_de_fusion` : `e438a1be61c3ee6e079fe7219abf4d336977a552`

## Qualification

| Point | Verdict | Fait | Source |
|---|---|---|---|
| Tête qualifiée | PASS | `ae3a2c9564c71e53cb10e07b26ce02cc2e96e946`, créée par Renovate le 2026-12-11T19:45:00Z sur le parent `108caaefdbcaaaa718467c8ba68420af4875bda0` (main du 2026-12-11) : c'est la tête fraîche, après le rebase natif attendu depuis `minimumReleaseAge` | commit GitHub de la tête, kube-ops#2145 |
| Merge-base et changements concurrents | PASS | la fusion est un **squash** (`e438a1be6...`, parent unique `18ea561e4bb09d9641ff1c998f260b02b92d41eb`, main du 2026-12-17T07:41:09Z) ; le diff porte 1 fichier et 1 ligne, l'image seule. La tête `ae3a2c95...` n'est donc pas dans l'historique de `main` : elle reste dans la PR et sur la branche Renovate (supprimée après la fusion) | `git show e438a1be6` |
| Checks à tête exacte | PASS | `docs-required`, `pr-scope-check`, `v1-contract`, `workflow-integrity` (App 15368) et `factory-review` (App 6102460) au succès sur `ae3a2c95` (runs du 2026-12-11, `pr-scope-check` rejoué les 12 et 13/12). `CodeRabbit` sans siège (`skipped`), `factory-review-attempt` `neutral` : ni l'un ni l'autre n'est un check requis | check-runs GitHub de la tête |
| Revue requise | PASS | `factory-review` au succès le 2026-12-11T19:55:41Z ; aucune demande de changement | check-runs GitHub de la tête |
| Voie de merge protégée | PASS | fusion par l'agent admin du Mac (D-2026-12-08-03) le 2026-12-17T07:41:18Z ; `scripts/optio/pr-gate.sh` : OK, aucun chemin réservé ; `pr-scope-check` vert | commentaire de merge de kube-ops#2145 |
| Fenêtre de redémarrage | PASS | fusion à 07:41:18Z, **hors** de la fenêtre 01:00–06:00 UTC qui protège les redémarrages de bases et de caches à volume | horodatage du commit de fusion |
| Âge du digest | PASS | l'image a été construite le 2026-12-07T23:11:39Z et publiée le 08/12 UTC : 9 jours au moment de la fusion, au-delà du `minimumReleaseAge` global de 3 jours de `renovate.json` | registre Docker Hub, API des manifests |

### Le check `renovate/stability-days`

Renovate n'infère pas la date de publication d'un digest : le check
`renovate/stability-days` est resté `pending` du 29/11 au merge, alors que le
digest était publié depuis plus de trois jours (constat de Paul du 2026-12-13).
Paul a mergé en acceptant ce statut explicitement (commentaires du 13/12 et du
17/12 sur kube-ops#2145). La fusion n'a donc pas assoupli le garde-fou : le
digest mergé était plus ancien que le minimum, et c'est l'inférence de Renovate,
pas l'âge réel, qui bloquait.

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
`k8s/optional/fleet/mysql.yaml`. La qualification de la tête `ae3a2c95...` est
close : tête fraîche, checks à tête exacte au vert, revue au vert, voie de merge
protégée, fusion hors de la fenêtre de redémarrage. Cette PR ne change aucun
manifeste : l'image en place est déjà le digest qualifié.

La qualification ne vaut pas pour un digest différent. Le contrat
`tests/harness/fleet-mysql-digest-qualification-test.sh` échoue si le desired
state et cette fiche divergent : une nouvelle PR Renovate (le digest
`sha256:2eefa371...`) exige une qualification refaite et cette fiche mise à
jour avant merge.

## Niveaux de preuve

- **STATIC** : digest, tête, fusion, fenêtre, âge du digest — `PASS`
  (contrat `tests/harness/fleet-mysql-digest-qualification-test.sh`).
- **CI** : la porte de la PR rejoue ce contrat (`v1-contract`) — `PASS`.
- **RECONCILED** : Argo `apps-platform` Synced/Healthy sur `e438a1be6` — `NOT_EXERCISED`
  (aucun accès cluster dans cette mission).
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
