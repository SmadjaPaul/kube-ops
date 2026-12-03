# La Suite : environnement jetable (PRD-52)

Calque de `k8s/optional/lasuite` synchronisé par l'Application `lasuite-e2e`
(`k8s/bootstrap/argocd-root/lasuite-e2e-application.yaml`). Rôle : rendre exécutables les
gates RUNTIME `DEP_READY`, `WOPI_AUTH_PASS`, `CNPG_RESTORE_PASS` et `USER_SHARE_PASS`.

- Namespace `lasuite`, routes `docs`/`drive`/`office.smadja.dev` sur `Gateway/internal`
  uniquement (aucune route publique). Mêmes manifests que la future production : les URL
  OIDC, `DB_HOST` et les NetworkPolicies ne sont pas réécrits.
- Donnée jetable : comptes de test e2e et documents de sonde seulement, aucune donnée
  personnelle. Elle est supprimée par le nettoyage ci-dessous avant toute promotion.
- Synchro automatique sans prune (parent et Applications filles). Stockage borné par
  `quota.yaml` (30Gi, 6 PVC) ; CPU/RAM bornés par conteneur (contrat PRD-148).

## Prérequis du merge

Le merge de l'Application déploie tout de suite. Merger seulement quand :

1. PRD-154 et PRD-155 sont mergés. Les secrets internes (clés Django, compte Office,
   secrets OIDC) sont générés ou copiés dans le cluster par ESO ; Redis et l'URI Yhub
   viennent des Services/CNPG. Ils ne sont pas des prérequis Doppler.
2. Les quatre identifiants S3 R2 externes sont présents dans `cluster/prd` :
   `bash scripts/doppler-presence-check.sh --project cluster --config prd` doit répondre
   `present=4 absent=0`. Ce contrôle ne lit que les noms. Ne pas utiliser le projet
   `infrastructure/prd` pour qualifier ces références.
3. Après la création des secrets ESO, Paul applique dans Authentik > Personnalisation >
   Plans les blueprints « Apps - La Suite Docs », « Apps - La Suite Drive » et
   « QA - E2E User v2 », puis vérifie les deux fournisseurs et que `e2e-user` et
   `e2e-user-secondary` sont actifs dans `family`.
4. Avant les scénarios, Paul injecte `E2E_PASSWORD` et `E2E_USER_B_PASSWORD` dans un
   runner de confiance ou les configure pour le workflow `lasuite-wopi`. Ne pas donner
   ces valeurs aux runners de PR publics ; ne jamais les afficher dans les logs.

## Séquence après merge

| Étape | Commande | Critère |
|---|---|---|
| 1. Réconcilié | `bash scripts/kubectl-ro.sh get applications.argoproj.io lasuite-e2e personal-docs personal-drive personal-office -n argocd` | 4 Applications `Synced` et `Healthy` |
| 2. `DEP_READY` | `just investigate lasuite` puis `bash scripts/kubectl-ro.sh get cluster.postgresql.cnpg.io,externalsecret,deploy,pod -n lasuite` | 3 `Cluster` « healthy », 6 ExternalSecret `SecretSynced`, pods `Ready`, 0 redémarrage en 15 min, `HTTPRoute` acceptées par `internal` |
| 3. `WOPI_AUTH_PASS` | workflow `lasuite-wopi` (kube-ops#2338), `workflow_dispatch` avec `drive_url=https://drive.smadja.dev`, `office_url=https://office.smadja.dev` | `WOPI_ADMIN_ENDPOINTS`, `WOPI_UPLOAD`, `WOPI_EDIT` PASS dans le rapport JUnit |
| 4. `USER_SHARE_PASS` | même run | `WOPI_SHARE` PASS (l'utilisateur B lit le document partagé) et refus inter-user du contrat PRD-148 sans exception |
| 5. `CNPG_RESTORE_PASS` | après une `ScheduledBackup` terminée, ajouter par PR un `Cluster` de restauration (`bootstrap.recovery` depuis `lasuite-cnpg-r2`, identifiants lecture seule) dans ce calque, modèle `k8s/applications/platform/pg-shared-restore-drill` ; relever l'id et le SHA-256 du document de sonde ; relancer le workflow avec `restore_item_id` et `restore_sha256` contre l'instance restaurée | Cluster restauré `healthy`, `WOPI_RESTORE` PASS, RTO noté |

Variables et secrets du dépôt pour le workflow : `LASUITE_WOPI_DRIVE_URL`,
`LASUITE_WOPI_OFFICE_URL` (variables) ; `E2E_PASSWORD`, `E2E_USER_B_PASSWORD` (secrets) ;
`WOPI_ADMIN_USERNAME`, `WOPI_ADMIN_PASSWORD` facultatifs (sans eux, seul le sous-test avec
identifiants est ignoré).

## Retour arrière et nettoyage

1. PR qui retire `lasuite-e2e-application.yaml` et sa ligne de
   `k8s/bootstrap/argocd-root/kustomization.yaml` (chemin réservé : merge par Paul).
   L'Application disparaît sans cascade : rien n'est encore supprimé.
2. Geste explicite (identité opérateur, hors scope `agent-operator`) :
   `kubectl -n argocd delete application personal-docs personal-drive personal-office`
   puis `kubectl delete namespace lasuite` (supprime les PVC CNPG jetables).
3. Vider le préfixe `homelab/lasuite` du bucket `homelab-backup-cnpg` et les objets de sonde
   des buckets média, avant toute promotion en production.

Promotion en production : hors de ce calque, par une décision et une PR dédiées, après
nettoyage.
