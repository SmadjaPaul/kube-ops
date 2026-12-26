# Monter Postmill de version

PLT-1075. Statut : **procédure `NOT_TESTED`** (aucune montée ni retour arrière joués).
Postmill applique ses migrations de base **au démarrage**, avant de servir. Prisma ne sait pas les
défaire (`migrate deploy` va seulement en avant).

## Avant la PR

1. Lire le `CHANGELOG.md` et `docs/operations-guide/upgrading.md` de Postmill à la nouvelle version :
   variables nouvelles, changements incompatibles, contrôles à faire avant.
2. Comparer `libraries/nestjs-libraries/src/database/prisma/migrations/` entre les deux versions.
   Noter dans la PR « aucune migration » ou la liste : le retour arrière en dépend.

## La PR

Renovate l'ouvre, sans fusion automatique.

- Même tag et même digest sur les cinq images de `k8s/applications/catalog/postmill/deployment.yaml`.
- CI `E2E Postmill MCP` verte. Si le contrôle de `nginx.conf` échoue : recopier
  `/app/docker/nginx.prod.conf` de l'image, puis remettre nos écarts (`proxy_cookie_domain`, routes fermées, lien « Code source »).
- Si le correctif Bluesky ne s'applique plus, ou si l'image d'origine se connecte : adapter ou
  retirer `patch-bluesky.cjs` et ses montages.
- Si `patch-images.cjs` ne s'applique plus (`tests/e2e-postmill-mcp/images.sh` échoue) : l'adapter, ou le retirer
  si l'amont sait générer une image par une adresse au choix. Sans lui, l'image échoue, le texte continue.
- Si `patch-agent.cjs` ne s'applique plus, ou si `tests/e2e-postmill-mcp/agent.sh` dit que l'image d'origine
  réussit : l'adapter, ou le retirer avec son montage. Sans lui, l'agent s'arrête dès qu'il utilise un outil.
- Mettre à jour `docs/postmill-code-source.md` (AGPL) dans la même PR : version, commit, image, correctifs
  (dernière section de la page). CI : `postmill-code-source-test.sh` et `code-source.sh`.
- `register-ai.cjs` (PLT-1084) charge le chiffrement compilé et le client Prisma de l'image : la CI le
  rejoue ; un échec nomme le code attendu.

## Juste avant le merge

Vérifier la dernière sauvegarde réussie (moins de 24 h) des bases `postmill` et `postmillinngest`
(dump logique de 04:20, Europe/Paris) et des volumes (Velero, 05:20 UTC) :

```bash
bash scripts/kubectl-ro.sh get cronjob -n databases pg-shared-homelab-dump \
  -o jsonpath='{.status.lastSuccessfulTime}{"\n"}'
bash scripts/kubectl-ro.sh get backups.velero.io -n velero -l velero.io/schedule-name=velero-daily-postmill \
  -o custom-columns=NOM:.metadata.name,PHASE:.status.phase,FIN:.status.completionTimestamp
```

Attendu : heure du dump de moins de 24 h, et dernière ligne Velero `Completed`. Sinon, ne pas merger.

Noter dans la PR l'heure du dump et le digest en service. Tout ce qui est écrit après le dump est
perdu si l'on restaure ce dump. S'il y a des migrations, ne pas merger avec des publications prévues
dans l'heure.

## Après le merge

```bash
just verify-delivery homelab postmill
bash scripts/kubectl-ro.sh logs -n postmill deploy/postmill -c patch-bluesky
bash scripts/kubectl-ro.sh logs -n postmill deploy/postmill -c patch-agent
bash scripts/kubectl-ro.sh logs -n postmill deploy/postmill -c register-ai
bash scripts/kubectl-ro.sh logs -n postmill deploy/postmill -c postmill --tail=200
```

Attendu : `PATCH_BLUESKY=applique`, `PATCH_AGENT=applique`, `POSTMILL_IA=INCHANGE` (`REGLAGE_MANUEL` si le fournisseur est saisi à la main ; au tout premier passage,
`AJOUTE` ou `AJOUTE_PRINCIPAL`, dans `register-ai` ou, sur une base neuve, dans `register-ai-attente`), `migrate-deploy-safe: migrations applied.`, et
`probe_success{postmill_ready="true"}` à 1. Puis, à la main : connexion, liste des publications,
un média visible, un brouillon créé.

## Revenir en arrière

Argo applique `main` : le retour passe par une PR `git revert` de la montée (les cinq images et
`nginx.conf` ensemble). Ne rien changer à la main dans le cluster.

- **Aucune migration** : le revert suffit.
- **Migrations appliquées** : le revert de l'image ne restaure pas le schéma, et le fonctionnement de
  l'ancienne version sur le nouveau schéma n'est pas garanti. Préférer corriger en avant (version
  suivante). Sinon, restaurer les dumps **des deux bases** pris avant la montée : cette opération
  écrase des données, **demande l'accord de Paul** et n'a jamais été prouvée
  (`docs/operations/pg-shared-app-restore-drill.md`).
- **Migration en échec** (le pod redémarre en boucle) : lire le journal, puis suivre
  `docs/operations-guide/schema-rollback.md` de Postmill. `migrate resolve` écrit dans la base :
  accord de Paul requis.
