# PLT-837 — Qualification du digest MySQL 8.4.13 de Fleet (kube-ops#2145)

Statut : **digest en place sur `main`, CI verte ; runtime non exercé** (2026-12-17).

La PR Renovate kube-ops#2145 a été mergée le 2026-12-17 à 07:41:15Z par l'agent
admin du Mac (décision de Paul, D-2026-12-08-03). Elle remplace le digest de
`mysql:8.4.13` du StatefulSet `fleet-mysql-fast` (namespace `fleet`,
`k8s/optional/fleet/mysql.yaml`).

| Élément | Valeur |
|---|---|
| Image avant | `mysql:8.4.13@sha256:a81d043930e51745522bd5c430961cf8286f0a23f0a9a2a6e0108f7ea71b0902` |
| Image en place | `mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378` |
| Commit sur `main` | `e438a1be61c3ee6e079fe7219abf4d336977a552` (fusion squash de #2145) |
| Diff | 1 fichier, 1 ligne : l'image seule |
| Ligne MySQL | 8.4 (LTS) ; `renovate.json` n'admet que 8.4 et 9.7 |

## Preuves

- **CI (niveau CI)** : les cinq checks requis de `kube-ops#2145` (`docs-required`,
  `pr-scope-check`, `workflow-integrity`, `v1-contract`, `factory-review`) sont au
  succès sur la tête de PR `ae3a2c9564c71e53cb10e07b26ce02cc2e96e946` le
  2026-12-11, de 19:45:17Z à 19:55:42Z ; `v1-contract` est au succès sur le commit
  de fusion `e438a1be61c3ee6e079fe7219abf4d336977a552` le 2026-12-17T07:49:26Z.
- **Fenêtre de redémarrage** : fusion à 07:41Z, hors de la fenêtre 01:00–06:00 UTC
  qui protège les redémarrages de bases.
- **`renovate/stability-days`** : resté `pending` du 29/11 au merge. Renovate
  n'infère pas la date de publication d'un digest. Paul a décidé de merger en
  acceptant ce statut (commentaires du 13/12 et du 17/12 sur kube-ops#2145) ; le
  digest avait plus de trois jours.

## Reste à prouver (NOT_PROVEN)

- Le pod `fleet-mysql-fast-0` (StatefulSet `fleet-mysql-fast`) redémarre sur ce
  digest et reste Ready.
- Une sauvegarde puis une restauration de la base Fleet réussissent sur la nouvelle image.

Ces deux points demandent un accès au cluster : ils restent à Paul ou à l'agent
admin du Mac.
