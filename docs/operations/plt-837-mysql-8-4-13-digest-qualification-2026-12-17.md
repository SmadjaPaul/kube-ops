# PLT-837 — Qualification du digest MySQL 8.4.13 de Fleet (kube-ops#2145)

Statut : **digest en place sur `main`, CI verte ; runtime non exercé** (2026-12-17).

La PR Renovate kube-ops#2145 a été mergée par Paul le 2026-12-17 à 07:41Z. Elle
remplace le digest de `mysql:8.4.13` du StatefulSet `fleet-mysql-fast`
(namespace `fleet`, `k8s/optional/fleet/mysql.yaml`).

| Élément | Valeur |
|---|---|
| Image avant | `mysql:8.4.13@sha256:a81d043930e51745522bd5c430961cf8286f0a23f0a9a2a6e0108f7ea71b0902` |
| Image en place | `mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378` |
| Commit sur `main` | `e438a1be61c3ee6e079fe7219abf4d336977a552` (fusion squash de #2145) |
| Diff | 1 fichier, 1 ligne : l'image seule |
| Ligne MySQL | 8.4 (LTS) ; `renovate.json` n'admet que 8.4 et 9.7 |

## Preuves

- **CI (niveau CI)** : `v1-contract` PASS sur le commit de fusion ; `docs-required`,
  `pr-scope-check`, `workflow-integrity` et `factory-review` PASS sur la tête de
  la PR le 2026-12-11.
- **Fenêtre de redémarrage** : fusion à 07:41Z, hors de la fenêtre 01:00–06:00 UTC
  qui protège les redémarrages de bases.
- **`renovate/stability-days`** : resté `pending` du 29/11 au merge. Renovate
  n'infère pas la date de publication d'un digest. Paul a mergé en l'acceptant ;
  le digest avait plus de trois jours.

## Reste à prouver (NOT_PROVEN)

- Le pod `fleet-mysql-fast` redémarre sur ce digest et reste Ready.
- Une sauvegarde puis une restauration de la base Fleet réussissent sur la nouvelle image.

Ces deux points demandent un accès au cluster : ils restent à Paul ou à l'agent
admin du Mac.
