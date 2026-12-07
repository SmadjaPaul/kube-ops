# La Suite E2E isolée — PRD-52

Cette application réutilise les manifests déclaratifs existants sous `k8s/optional/lasuite` via la Kustomization explicite `k8s/optional/kustomization.yaml`. Elle ne copie pas leurs charts. Le rendu crée seulement des ressources préfixées `e2e-` dans `e2e-lasuite`, des Applications enfants `e2e-personal-*`, trois clusters CNPG distincts, un Valkey séparé et des clients OIDC E2E.

Le parent Argo `lasuite-e2e` peut apparaître après merge, mais il n'a pas de synchronisation automatique. Les Applications enfants gardent également la synchronisation manuelle. Aucun workload ne doit être déployé avant que Paul ait validé les prérequis et activé explicitement la synchronisation.

Le merge de cette PR ne doit pas produire d'effet runtime Authentik. Bien que l'Application Authentik se réconcilie par GitOps indépendamment du sync manuel des Applications La Suite, le blueprint et les générateurs/ExternalSecrets OIDC E2E restent exclus de sa Kustomization active ; aucun secret, client ou provider E2E ne sera donc créé par ce merge. Leur activation exige une PR propriétaire distincte après revue des prérequis. Une fois activés, le retrait ultérieur des fichiers dans Git ne supprimera pas les objets Authentik déjà créés.

## Périmètres isolés

- **Namespace et Argo** : `e2e-lasuite` porte le label `kube-ops.dev/environment=e2e`. Les destinations autorisées sont ajoutées au projet `applications`. Les trois noms d'Application et releases Helm commencent par `e2e-`.
- **Réseau et URL** : les seuls hostnames sont `docs-e2e.smadja.dev`, `drive-e2e.smadja.dev` et `office-e2e.smadja.dev`, sur la Gateway `internal`. DNS privé doit les résoudre vers la VIP Gateway `10.0.20.192`. La politique Cilium refuse l'ingress et l'egress par défaut, n'autorise que Gateway, DNS, Authentik, la VIP privée, les services du namespace E2E et R2.
- **Base** : `e2e-lasuite-docs-db`, `e2e-lasuite-yhub-db` et `e2e-lasuite-drive-db` sont des clusters CNPG séparés, chacun avec son propre volume. Aucun endpoint ni Secret CNPG de production n'est référencé.
- **OIDC** : les providers `lasuite-docs-e2e` et `lasuite-drive-e2e` sont décrits dans un blueprint dormant, avec callbacks stricts dédiés, scopes `openid profile email groups` et les groupes `family` / `authentik-admins`. Les manifestes ESO séparés sont aussi dormants. L'activation propriétaire ultérieure doit d'abord produire les sources T3 séparées ; aucun secret ni client E2E n'est créé par cette PR. Les comptes de test existants restent des identités de test distinctes des comptes personnels.
- **R2** : trois buckets dédiés (`lasuite-e2e-docs-media`, `lasuite-e2e-drive-media`, `lasuite-e2e-cnpg-backup`) et le préfixe `lasuite-e2e/` dans le bucket CNPG dédié. Les credentials doivent être limités côté Cloudflare au bucket E2E concerné ; les clés CNPG statiques ne peuvent pas être considérées isolées par la seule présence d'un préfixe dans `destinationPath`. Les clés de production `R2_LASUITE_*` et `R2_CNPG_WRITER_*` ne sont pas utilisées. `R2_S3_ENDPOINT` ne contient que l'endpoint, pas de credential.
- **Capacité** : ResourceQuota `requests.cpu=2500m`, `requests.memory=8Gi`, `limits.cpu=24`, `limits.memory=22Gi`, `requests.storage=30Gi`, huit PVC au plus. Les charts Docs v6.0.4, Drive v0.25.3 et Collabora 1.3.7 ont été rendus depuis leurs versions déclarées : leurs Pods permanents consomment environ 435m CPU / 4.84Gi de requests (requests CPU abaissées dans l'overlay E2E seulement, production inchangée) et 16 CPU / 13Gi de limits, avant les Jobs d'initialisation. Les plafonds 8Gi/22Gi et 2500m/24 CPU couvrent l'estimation des Jobs simultanés. Mesure du 07/12/2026 (Prometheus, nœud unique `homeops-01`) : CPU demandée 9,63 sur 11,95 cœurs (maximum 10,1 sur 72 h), mémoire demandée environ 33 Gi sur 46 Gi, CPU utilisée environ 3,3 cœurs. La recette tient, y compris avec le pic observé à 11,2 cœurs demandés. L'usage réel de La Suite et le stockage restent `NOT_TESTED` : relever la consommation après le premier sync.

## Prérequis avant toute synchronisation manuelle

1. Paul vérifie et réserve les noms DNS privés `docs-e2e.smadja.dev`, `drive-e2e.smadja.dev` et `office-e2e.smadja.dev`, tous vers `10.0.20.192`, puis confirme les routes `Gateway/internal` sans listener public.
2. Créer/configurer dans R2 les trois buckets dédiés E2E. Créer des credentials distincts, chacun limité côté fournisseur à un seul bucket : Docs média, Drive média ou CNPG backup. Ajouter dans `cluster/prd` les clés suivantes, sans réutiliser un credential plus large :
   - `R2_LASUITE_E2E_DOCS_ACCESS_KEY_ID`
   - `R2_LASUITE_E2E_DOCS_SECRET_ACCESS_KEY`
   - `R2_LASUITE_E2E_DRIVE_ACCESS_KEY_ID`
   - `R2_LASUITE_E2E_DRIVE_SECRET_ACCESS_KEY`
   - `R2_LASUITE_E2E_CNPG_ACCESS_KEY_ID`
   - `R2_LASUITE_E2E_CNPG_SECRET_ACCESS_KEY`
   `R2_S3_ENDPOINT` est la seule référence partagée. Les identifiants doivent être limités côté R2 avant que les ESO puissent les lire.
3. Vérifier les seuls noms Doppler avec `bash scripts/doppler-safe.sh has KEY -p cluster -c prd`. Ne pas afficher ni lire une valeur. Une clé manquante ou un scope non vérifié bloque l'activation.
4. Le merge de cette PR ne synchronise pas les ressources Authentik E2E dormantes. Après validation des prérequis, Paul ouvre ou autorise une PR d'activation distincte pour inclure le blueprint et les générateurs/ExternalSecrets dans la Kustomization Authentik ; le sync Authentik est indépendant du sync manuel des Applications La Suite. Appliquer le plan `Apps - La Suite E2E` seulement après `SecretSynced` et revue des hostnames/groupes.
5. Avant le sync, refaire le rendu des trois charts et comparer les requêtes/limites agrégées contre ResourceQuota, puis vérifier l'allocatable mémoire/CPU et les demandes déjà placées sur le cluster. La ResourceQuota borne le namespace ; elle ne prouve pas la capacité des nœuds.
6. Après validation, Paul lance manuellement le parent Argo et les trois Applications enfants, une à une. Cette PR n'inclut ni commande d'apply ni activation automatique.

## Qualification après activation

1. Confirmer les trois Applications `Synced`/`Healthy`, les trois clusters CNPG `healthy`, les ExternalSecrets `SecretSynced`, les Pods `Ready`, les HTTPRoutes acceptées et le DNS privé avant tout parcours utilisateur.
2. Qualifier WOPI avec les seules URL E2E et vérifier les refus des endpoints d'administration Collabora.
3. Lancer une vraie sauvegarde des trois bases vers le préfixe E2E, vérifier son objet par son nom/metadata, puis restaurer vers un cluster E2E neuf et distinct. Ne jamais prendre une sauvegarde de production comme source du test.
4. Utiliser les comptes de test distincts pour le login OIDC, le partage utilisateur-à-utilisateur et les refus inter-utilisateurs. Une ressource GitOps ou un Pod Ready ne prouve pas ces parcours.

## Nettoyage borné

Le nettoyage est une opération propriétaire après revue des ressources. D'abord retirer `lasuite-e2e-application.yaml` et son entrée de la Kustomization racine par PR, pour que l'Application parente ne soit pas recréée. Vérifier ensuite que le namespace porte `kube-ops.dev/environment=e2e` et que les destinations des trois Applications sont toutes `e2e-lasuite`. Supprimer uniquement les Applications `e2e-personal-docs`, `e2e-personal-drive`, `e2e-personal-office` et le namespace `e2e-lasuite`. Ne jamais supprimer `lasuite`, une base ou une Application sans le préfixe `e2e-`.

Authentik conserve ses blueprints appliqués séparément de GitOps. Paul retire dans **Applications / Providers** uniquement `La Suite Docs E2E`, `La Suite Drive E2E` et leurs providers `lasuite-docs-e2e` / `lasuite-drive-e2e`, puis supprime les seuls Secrets source `oidc-e2e-lasuite--docs` et `oidc-e2e-lasuite--drive` et leurs générateurs ESO. Le retrait d'un fichier blueprint dans Git ne supprime pas automatiquement l'objet Authentik.

Les objets externes se traitent séparément avec leurs credentials dédiés : vider seulement `lasuite-e2e-docs-media`, `lasuite-e2e-drive-media` et le préfixe `s3://lasuite-e2e-cnpg-backup/lasuite-e2e/`. Les clés R2 E2E sont révoquées après vérification de leur scope fournisseur. Laisser les données de production intactes. Si les scopes R2 n'ont pas été vérifiés ou qu'une cible n'est pas exactement l'une de ces trois, arrêter sans suppression.
