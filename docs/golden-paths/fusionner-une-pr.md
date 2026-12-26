# Golden path : fusionner une PR et contrôler le déploiement

Qui fusionne une PR de ce dépôt, à quelles conditions, et que vérifier ensuite. Retour à la [page d'entrée](../golden-paths.md). Règle : homelab-infra `docs/decisions.md`, D-2026-12-08-03 et ses amendements. Le tableau donne la règle de base ; un amendement temporaire peut la changer : le journal prime, le lire avant de fusionner. Procédure exacte : [factory-merge](../operations/factory-merge.md).

## Qui fusionne

| Acteur | Fusion |
|---|---|
| Agent d'exécution ou de relecture de la Factory | jamais |
| Mergeur automatique | PR prête, hors chemins réservés, contrôles verts sur la tête exacte |
| Agent d'administration mandaté | après relecture indépendante et contrôles verts, par la procédure de `factory-merge` |
| Propriétaire | chemins réservés, `MANDAT`, règles de fusion et exceptions de sécurité |

## Avant la fusion

1. Relire la tête exacte : un commit de plus demande une nouvelle relecture du delta.
2. Contrôles requis verts : `docs-required`, `pr-scope-check`, `v1-contract`, `workflow-integrity`, `factory-review`. Un contrôle absent ou en cours n'est pas vert.
3. Application avec données : sauvegarde récente et retour arrière écrits dans la PR.
4. Garder la PR en brouillon tant qu'elle ne doit pas être fusionnée.

## Après la fusion

1. Le workflow `Post-merge verify` attend qu'Argo CD applique le commit, puis lance `just app-test <app> <ns> --phase runtime`.
2. Lire sa décision : `NONE`, `NOTIFY`, `REVERT` ou `ESCALATE`. Détail : [post-merge-verify](../operations/post-merge-verify.md).
3. `mise run status-app <app>` donne l'état. Un job vert avec un avertissement n'est pas une preuve.

## Revenir en arrière

- Déploiement cassé d'une application ordinaire sans données : le revert est ouvert et fusionné automatiquement.
- Application avec PVC ou base : pas de revert automatique. Un revert ne défait pas une migration et ne restaure aucune donnée.
