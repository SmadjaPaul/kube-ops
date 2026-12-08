# La Suite E2E isolée — PRD-52

Cette application réutilise les manifests déclaratifs existants sous `k8s/optional/lasuite` via la Kustomization explicite `k8s/optional/kustomization.yaml`. Elle ne copie pas leurs charts. Le rendu crée seulement des ressources préfixées `e2e-` dans `e2e-lasuite`, des Applications enfants `e2e-personal-*`, trois clusters CNPG distincts, un Valkey séparé et des clients OIDC E2E.

Le parent Argo `lasuite-e2e` peut apparaître après merge, mais il n'a pas de synchronisation automatique. Les Applications enfants gardent également la synchronisation manuelle. Aucun workload ne doit être déployé avant que Paul ait validé les prérequis et activé explicitement la synchronisation.

Les clients OIDC E2E sont actifs dans Authentik : l'Application `authentik` se synchronise seule, génère les deux secrets clients (ESO) puis applique le blueprint `Apps - La Suite E2E`. Le retrait ultérieur des fichiers dans Git ne supprime pas les objets Authentik créés.

## Périmètres isolés

- **Namespace et Argo** : `e2e-lasuite` porte le label `kube-ops.dev/environment=e2e`. Les destinations autorisées sont ajoutées au projet `applications`. Les trois noms d'Application et releases Helm commencent par `e2e-`.
- **Réseau et URL** : les seuls hostnames sont `docs-e2e.smadja.dev`, `drive-e2e.smadja.dev` et `office-e2e.smadja.dev`, sur la Gateway `internal`. DNS privé doit les résoudre vers la VIP Gateway `10.0.20.192`. La politique Cilium refuse l'ingress et l'egress par défaut, n'autorise que Gateway, DNS, Authentik, la VIP privée, les services du namespace E2E et R2.
- **Médias** : `/media/` de Docs et Drive va au proxy `e2e-lasuite-media` (`media.yaml`). Le backend autorise chaque lecture (`media-auth`) et signe la requête ; le proxy n'a aucune clé et les buckets restent privés. L'envoi direct vers Drive exige aussi la règle CORS R2 (homelab-infra, racine `cloudflare-r2`).
- **Base** : `e2e-lasuite-docs-db`, `e2e-lasuite-yhub-db` et `e2e-lasuite-drive-db` sont des clusters CNPG séparés, chacun avec son propre volume. Aucun endpoint ni Secret CNPG de production n'est référencé.
- **OIDC** : les providers `lasuite-docs-e2e` et `lasuite-drive-e2e` sont décrits dans le blueprint `apps-lasuite-e2e.yaml`, avec callbacks stricts dédiés, scopes `openid profile email groups` et les groupes `family` / `authentik-admins`. Les sources T3 `oidc-e2e-lasuite--docs` et `--drive` sont générées dans `auth` et copiées dans `e2e-lasuite` par le store `k8s-auth`. Les comptes de test existants restent des identités de test distinctes des comptes personnels.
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
4. Après synchronisation d'`authentik`, vérifier que les deux ExternalSecrets `oidc-e2e-lasuite--*` sont `SecretSynced` et que le plan `Apps - La Suite E2E` est en succès.
5. Avant le sync, refaire le rendu des trois charts et comparer les requêtes/limites agrégées contre ResourceQuota, puis vérifier l'allocatable mémoire/CPU et les demandes déjà placées sur le cluster. La ResourceQuota borne le namespace ; elle ne prouve pas la capacité des nœuds.
6. Après validation, Paul lance manuellement le parent Argo et les trois Applications enfants, une à une. Cette PR n'inclut ni commande d'apply ni activation automatique.

## Qualification après activation

1. Confirmer les trois Applications `Synced`/`Healthy`, les trois clusters CNPG `healthy`, les ExternalSecrets `SecretSynced`, les Pods `Ready`, les HTTPRoutes acceptées et le DNS privé avant tout parcours utilisateur.
2. Qualifier WOPI avec les seules URL E2E et vérifier les refus des endpoints d'administration Collabora.
3. Lancer une vraie sauvegarde des trois bases vers le préfixe E2E, vérifier son objet par son nom/metadata, puis restaurer vers un cluster E2E neuf et distinct. Ne jamais prendre une sauvegarde de production comme source du test.
4. Utiliser les comptes de test distincts pour le login OIDC, le partage utilisateur-à-utilisateur et les refus inter-utilisateurs. Une ressource GitOps ou un Pod Ready ne prouve pas ces parcours.

## Parcours utilisateur (USER)

Comptes : A = `e2e-user`, B = `e2e-user-secondary` (mots de passe : `docs/operations/lasuite-secrets.md`, jamais copiés ailleurs). Deux navigateurs ou profils. B se connecte une fois à chaque application avant le premier partage. Données synthétiques seulement. Noter PASS ou FAIL par ligne dans PRD-52.

| N° | Geste | Résultat attendu |
|---|---|---|
| D1 | Docs, A : se connecter, créer le document `recette-docs`, saisir du texte, recharger | texte conservé |
| D2 | A : insérer une image, recharger ; ouvrir aussi son URL `/media/…` | image visible |
| D3 | B et une fenêtre anonyme : ouvrir l'URL du document puis l'URL de l'image, avant tout partage | refus |
| D4 | A partage à B en édition ; les deux écrivent en même temps | textes synchronisés, image visible pour B |
| D5 | A retire B ; B recharge le document et l'image | refus |
| R1 | Drive, A : envoyer un `.txt`, une image et un `.docx`, puis les télécharger | envoi sans erreur CORS, empreintes SHA-256 identiques |
| R2 | A : prévisualiser l'image | image visible |
| R3 | A : modifier le `.docx` dans Collabora, fermer, rouvrir | modification conservée |
| R4 | B et anonyme : ouvrir l'URL de téléchargement `/media/…` du `.txt` | refus |
| R5 | A partage à B ; B télécharge ; A retire B ; B réessaie | accès puis refus |
| O1 | `https://office-e2e.smadja.dev/cool/getMetrics` et `/browser/dist/admin/admin.html` | refus |

R3, R4, R5 et O1 ont un scénario automatique (`tests/e2e/specs/lasuite-wopi.spec.ts`), à lancer depuis un poste de confiance.

## Sauvegarde et restauration

Les trois bases ont une `ScheduledBackup` immédiate puis quotidienne et l'archivage WAL vers `s3://lasuite-e2e-cnpg-backup/lasuite-e2e`. Les objets média (buckets R2) n'ont **pas** de sauvegarde planifiée : accepté pour cette recette jetable, bloquant pour la production.

Preuve de restauration des bases, après les parcours (une base à la fois : Drive, Docs, yhub) :

1. Relever le repère : identifiant de l'élément R1 ou du document D1, et nombre de lignes (`drive_item`, `impress_document`).
2. Créer un `Backup` à la demande (méthode `plugin`, comme les `ScheduledBackup`) et attendre `completed`.
3. Appliquer le seul document voulu de `restore-drill.yaml` ; attendre le cluster `healthy`.
4. Lire dans le cluster restauré le même identifiant et le même nombre ; noter la durée.
5. Supprimer uniquement ce cluster `*-restore` (geste du propriétaire si l'agent ne peut pas supprimer ; `cnpg.io/hibernation=on` arrête le pod en attendant).

Preuve de restauration des médias : appliquer `media-restore-drill.yaml` et lire le journal du Job `e2e-lasuite-media-restore-drill` (dernière ligne `MEDIA_RESTORE=PASS`). Il copie les deux buckets, les sauvegarde dans un dépôt restic chiffré, restaure, puis compare chaque objet à sa source. Mot de passe restic généré dans le cluster (jetable avec la recette).

### Preuves du 08/12/2026 (RUNTIME, périmètre E2E seulement)

| Preuve | Résultat |
|---|---|
| Base Drive | PASS : restaurée en 79 s, 25 tables sur 25 identiques à la source (nombre de lignes et empreinte), 3 témoins `recette-*` présents |
| Base Docs | PASS : restaurée en 120 s, 35 tables sur 35 identiques, `recette-docs` présent |
| Base yhub | PASS : restaurée en 96 s, 4 tables sur 4 identiques, contenu de `recette-docs` présent |
| Médias | PASS : 5 objets sauvegardés, restaurés et identiques (`rclone check --download`), 3 témoins `recette-*`, Job en 42 s |
| WOPI hors O1 | PASS : CheckFileInfo, GetFile, PutFile et Lock sans jeton ou avec un jeton faux refusés (403) ; session WOPI anonyme refusée (401) |

Limites : jeton valide d'un fichier présenté sur un autre, et hôte WOPI non autorisé côté Collabora, non testés au runtime. Drive exige la preuve WOPI signée par Collabora sur toute l'API hôte (clé publiée par la discovery) : les scénarios `WOPI_EDIT` et `WOPI_RESTORE` de `tests/e2e/specs/lasuite-wopi.spec.ts`, qui appellent cette API avec le jeton seul, ne peuvent pas passer sur cette cible et restent à corriger avant toute exécution automatique.

## Passage en production : mandat d'activation

Décision en vigueur : D5 (D-2026-12-04-01), « La Suite E2E isolé avant production ». Rien n'est promu automatiquement, et les preuves E2E ne valent pas production. Rien de ce qui suit n'a tourné en production.

### Autorisation demandée à Paul

« J'active La Suite en production : je merge kube-ops#2540 (Application Argo) ; un agent arrête la recette E2E sans rien supprimer et synchronise les applications une par une. » Cet accord couvre deux limites : sauvegardes chez le même fournisseur (R2) que la source, sans Bucket Lock (La Suite peut supprimer ses propres sauvegardes, pas celles des autres) ; broker Celery sans persistance.

Geste qui exige ses mains : copier sur papier `RESTIC_LASUITE_PASSWORD` depuis Doppler `cluster/prd` (aucun agent ne le lit). Il ne bloque pas la mise en service : les deux CronJobs restic sont livrés suspendus. Il bloque l'usage avec de vraies données, car les médias n'ont pas de sauvegarde avant leur reprise par PR.

### Capacité (mesure du 08/12/2026, 16:00 UTC)

Nœud `homeops-01` : CPU demandée 11025m sur 11950m, mémoire demandée 40648 Mi sur 47541 Mi, recette en marche. La recette demande au moins 595m et 5280 Mi, la production demande autant.

| Après | Demande ajoutée | CPU libre | Mémoire libre |
| --- | --- | --- | --- |
| arrêt de la recette | -595m, -5280 Mi | 1520m | 12173 Mi |
| `lasuite` (3 bases, Valkey, proxy média) | 320m, 1312 Mi | 1200m | 10861 Mi |
| `personal-docs` | 105m, 1792 Mi | 1095m | 9069 Mi |
| `personal-office` | 100m, 1024 Mi | 995m | 8045 Mi |
| `personal-drive` | 70m, 1152 Mi | 925m | 6893 Mi |

Les Jobs d'installation et de sauvegarde et les runners CI s'ajoutent le temps de leur exécution. Mesurer de nouveau avant chaque synchro ; s'arrêter si un Pod reste `Pending`.

### Étapes

| # | Étape | Qui | Impact | Retour arrière |
| --- | --- | --- | --- | --- |
| 0 | Fait le 08/12 : homelab-infra#937 mergée et appliquée (bucket `homelab-backup-lasuite`, identités, mot de passe) ; kube-ops#2535 (`/media`), #2537 (sauvegardes) et #2538 (contrôle WOPI) mergées | agent | aucun Pod | revert de PR ; les ressources R2 restent |
| 1 | Fait le 08/12 : homelab-infra#936 mergée, CORS du bucket Drive appliquée | agent | le navigateur peut écrire dans le bucket Drive de production avec une URL signée | PR qui change la règle (une suppression est refusée par ARC) |
| 2 | Mesurer le nœud ; arrêter la recette sans rien supprimer (CronJobs et trois `ScheduledBackup` suspendus, Deployments à 0, trois clusters CNPG `cnpg.io/hibernation=on`) | agent | `*-e2e.smadja.dev` indisponibles | `hibernation=off`, puis synchro de `lasuite-e2e` |
| 3 | Merger kube-ops#2540 | Paul (chemin réservé) | aucun Pod (synchro manuelle) | PR qui retire l'Application |
| 4 | Synchroniser `lasuite`, puis `personal-docs`, `personal-office`, `personal-drive` | agent | La Suite démarre ; `docs`, `drive`, `office.smadja.dev` doivent résoudre sur le LAN vers `10.0.20.192` | Deployments à 0, CronJobs et `ScheduledBackup` suspendus (`spec.suspend: true`), clusters CNPG hibernés |
| 5 | Vérifier ExternalSecrets, CNPG sains, aucun refus Cilium ; une sauvegarde par base ; après la copie papier, reprendre les CronJobs restic par PR et lancer un Job `lasuite-media-restic-backup` | agent | écritures dans `homelab-backup-lasuite` | aucun |
| 6 | Restaurer depuis les dépôts de production dans des cibles jetables ; parcours utilisateur (connexion, dépôt, édition Office, pièce jointe) | agent ; connexion par Paul | données de test seulement | aucun |

Retour arrière général, dans cet ordre : arrêter `lasuite` comme à l'étape 4, relancer la recette, puis revert du commit de #2540 par PR. `root` (prune automatique) supprime alors le seul objet Application `lasuite`, qui n'a pas de finalizer : le namespace, les bases, les volumes, les Applications `personal-*`, les routes et les noms DNS restent. Le revert seul n'arrête donc rien. Ne jamais supprimer l'Application `lasuite` avec cascade (interface ou CLI Argo CD) : les `Cluster` CNPG et le namespace partiraient avec leurs PVC (les volumes `longhorn-fast` sont en `Retain`, les sauvegardes R2 restent). Ne supprimer ni namespace, ni base, ni bucket.

Sauvegardes en service : WAL et sauvegarde quotidienne des trois bases dès la synchro de `lasuite` ; médias aucune tant que les deux CronJobs restic sont suspendus. Avant de lever la suspension, livrer le test de la politique réseau de la sauvegarde (constats en commentaire de #2537).

La sauvegarde des médias limite la copie à 20 Gi, et l'offre gratuite R2 à 10 Go au total : surveiller la taille.

### Accès des agents aux documents (hors de cette activation)

Natif et déclaré : API externe `/external_api/v1.0/` (jeton OIDC), non activée (`OIDC_RESOURCE_SERVER_ENABLED` absent). Une fois activée : lire la liste et les documents, créer un sous-document ; ajouter `create` et `formatted_content` à `EXTERNAL_API` permet de créer et de lire en Markdown. Modifier un document Docs existant passe par le serveur collaboratif (`PATCH /collaboration/ydoc/v1/docs/<id>`, mise à jour Yjs), qui n'accepte que le cookie de session `docs_sessionid` (12 h) ou le jeton interne de Django : un jeton OIDC délégué est refusé (code lu à v6.0.4). Un agent ne peut donc pas le faire avec une identité déléguée sans détenir un identifiant Docs. Exception : un document partagé par lien public en édition accepte ce PATCH sans identifiant, de la part de tout client qui atteint l'hôte ; ne pas s'en servir pour les agents. Dans Drive (v0.25.3), l'API externe ne remplace pas un fichier, et WOPI PutFile exige la preuve signée par Collabora. L'espace éditable par les agents reste SilverBullet. Identités, audience Authentik et connecteur MCP relèvent du chantier des agents (D-2026-12-07-08).

## Nettoyage borné

Le nettoyage est une opération propriétaire après revue des ressources. D'abord retirer `lasuite-e2e-application.yaml` et son entrée de la Kustomization racine par PR, pour que l'Application parente ne soit pas recréée. Vérifier ensuite que le namespace porte `kube-ops.dev/environment=e2e` et que les destinations des trois Applications sont toutes `e2e-lasuite`. Supprimer uniquement les Applications `e2e-personal-docs`, `e2e-personal-drive`, `e2e-personal-office` et le namespace `e2e-lasuite`. Ne jamais supprimer `lasuite`, une base ou une Application sans le préfixe `e2e-`.

Authentik conserve ses blueprints appliqués séparément de GitOps. Paul retire dans **Applications / Providers** uniquement `La Suite Docs E2E`, `La Suite Drive E2E` et leurs providers `lasuite-docs-e2e` / `lasuite-drive-e2e`, puis supprime les seuls Secrets source `oidc-e2e-lasuite--docs` et `oidc-e2e-lasuite--drive` et leurs générateurs ESO. Le retrait d'un fichier blueprint dans Git ne supprime pas automatiquement l'objet Authentik.

Les objets externes se traitent séparément avec leurs credentials dédiés : vider seulement `lasuite-e2e-docs-media`, `lasuite-e2e-drive-media` et le préfixe `s3://lasuite-e2e-cnpg-backup/lasuite-e2e/`. Les clés R2 E2E sont révoquées après vérification de leur scope fournisseur. Laisser les données de production intactes. Si les scopes R2 n'ont pas été vérifiés ou qu'une cible n'est pas exactement l'une de ces trois, arrêter sans suppression.
