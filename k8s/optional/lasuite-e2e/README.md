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
- **Capacité** : ResourceQuota `requests.cpu=2500m`, `requests.memory=8Gi`, `limits.cpu=24`, `limits.memory=22Gi`, `requests.storage=30Gi`, huit PVC au plus. Les charts Docs v6.0.4 (v6.1.1 depuis, mêmes ressources), Drive v0.25.3 et Collabora 1.3.7 ont été rendus depuis leurs versions déclarées : leurs Pods permanents consomment environ 435m CPU / 4.84Gi de requests (requests CPU abaissées dans l'overlay E2E seulement, production inchangée) et 16 CPU / 13Gi de limits, avant les Jobs d'initialisation. Les plafonds 8Gi/22Gi et 2500m/24 CPU couvrent l'estimation des Jobs simultanés. Mesure du 07/12/2026 (Prometheus, nœud unique `homeops-01`) : CPU demandée 9,63 sur 11,95 cœurs (maximum 10,1 sur 72 h), mémoire demandée environ 33 Gi sur 46 Gi, CPU utilisée environ 3,3 cœurs. La recette tient, y compris avec le pic observé à 11,2 cœurs demandés. L'usage réel de La Suite et le stockage restent `NOT_TESTED` : relever la consommation après le premier sync.

## Recette : marche et arrêt

Git déclare l'état de la recette, bases comprises : `patches/stopped.yaml` et un patch de `../kustomization.yaml` mettent à 0 ce qui est arrêté, et `patches/stopped.yaml` porte `cnpg.io/hibernation` pour les trois clusters CNPG. Aujourd'hui Docs (v6.1.1, recette jouée le 25/12/2026), Drive et Collabora sont arrêtés et les trois bases dorment ; les volumes et l'archive R2 restent.

- Relance : retirer l'arrêt de l'application voulue, passer l'hibernation de ses bases à `"off"`, fusionner, puis synchroniser `lasuite-e2e` et l'Application enfant.
- Arrêt, en deux temps. D'abord les répliques à 0 (`lasuite-media` et `lasuite-valkey` compris), fusionner, synchroniser `lasuite-e2e` puis l'Application enfant. Ensuite l'hibernation à `"on"`, fusionner, synchroniser `lasuite-e2e` seule. Bases déjà endormies, le Job `migrate` de l'enfant attendrait sans fin.
- Annuler une relance par un revert ne suffit pas : l'annotation disparaît et les bases restent éveillées. Suivre « Arrêt ».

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

Limites : jeton valide d'un fichier présenté sur un autre, et hôte WOPI non autorisé côté Collabora, non testés au runtime. Drive exige la preuve WOPI signée par Collabora sur toute l'API hôte (clé publiée par la discovery) : `tests/e2e/specs/lasuite-wopi.spec.ts` vérifie que cette API refuse les appels non signés (`WOPI_PROOF_REQUIRED`) et relit le document restauré par `/media/` (`WOPI_RESTORE`). `WOPI_EDIT` signe ses appels (LOCK, PutFile, GetFile, UNLOCK) avec la clé de la recette (Secret `e2e-lasuite-office-proof`), lue dans le fichier `WOPI_PROOF_KEY_FILE` (droits `600`, cible `*-e2e` seulement) ; sans ce fichier il échoue, comme `WOPI_RESTORE_HOST_API` (relecture signée du document restauré). Ne jamais lui donner la clé de production. Scénarios réécrits : NOT_TESTED au runtime.

## Passage en production : ce qui manque

Décision en vigueur : D5 (D-2026-12-04-01), « La Suite E2E isolé avant production ». Rien n'est promu automatiquement, et les preuves E2E ne valent pas production. État au 08/12/2026 de `k8s/optional/lasuite` :

Prêt : fournisseurs OIDC `lasuite-docs` et `lasuite-drive` importés dans Authentik, secrets générés dans le cluster ; 5 clés Doppler S3 présentes ; sauvegarde CNPG déclarée ; méthodes de restauration prouvées.

Bloquant, à livrer avant l'activation :

1. Capacité. Le 08/12 le nœud unique porte 99 % de CPU demandée et 95 % de mémoire. La base demande environ 1,25 CPU et 4,84 Gi ; la recette E2E en rend environ 0,65 CPU et 5,4 Gi. Il faut reprendre en production les `requests` réduites de la recette, et libérer du CPU.
2. Médias illisibles : aucune route `/media` ni proxy d'autorisation dans la base (ils n'existent que dans `media.yaml` de la recette).
3. Envoi Drive : aucune règle CORS sur le bucket `homelab-lasuite-drive` (homelab-infra, racine `cloudflare-r2` ; seule la recette en a une).
4. Médias sans sauvegarde planifiée. Cible proposée : le modèle PLT-286 (copie des buckets, puis dépôt restic chiffré avec rétention et alerte). Elle reste chez le même fournisseur que la source : à accepter ou à doubler.
5. Application Argo de production absente (chemin réservé `k8s/bootstrap/argocd-root/`).

À vérifier au premier démarrage : `docs.smadja.dev`, `drive.smadja.dev` et `office.smadja.dev` doivent résoudre sur le LAN vers la Gateway interne `10.0.20.192` (ils résolvent vers Cloudflare aujourd'hui) ; politiques Cilium de la base jamais exécutées ; première sauvegarde puis restauration depuis le dépôt de production (identifiant d'écriture R2 partagé : accord du propriétaire, D-2026-11-16-09) ; broker Celery sans persistance.

Geste du propriétaire : décider l'activation. Ensuite un agent livre les points 1 à 4, puis la PR du point 5, que le propriétaire merge.

## Production en veille

`../lasuite/veille.yaml` met la production à zéro réplique et endort ses trois bases ; Drive l'est déjà, sans route. Volumes, buckets, archives R2, secrets et routes de Docs restent ; la copie restic des médias continue. `docs.smadja.dev` répond 503.

Après la fusion, dans cet ordre (bases endormies, le Job `migrate` de Docs attendrait sans fin) :

1. Dans `lasuite`, synchroniser seulement l'Application `personal-docs`.
2. Sans saisie depuis une minute, synchroniser `personal-docs`, puis attendre la fin de ses Jobs et l'arrêt de ses pods.
3. Dans `lasuite`, synchroniser seulement les Deployments `lasuite-media` et `lasuite-valkey` : yhub garde les dernières saisies dans Valkey, sans persistance, avant de les écrire en base.
4. Dans `lasuite`, synchroniser seulement les `Cluster` et `ScheduledBackup` de Docs et de yhub : les bases s'endorment. Jamais d'élagage de l'application entière.

Reprise de Docs : passer l'hibernation de `lasuite-docs-db` et `lasuite-yhub-db` à `"off"` et les synchroniser, puis annuler ce changement et synchroniser `lasuite` et `personal-docs`. Un revert seul peut laisser une base endormie : vérifier l'annotation. Drive se reprend à part : sa route `fichiers.smadja.dev` peut être prise par OpenCloud.

## Nettoyage borné

Le nettoyage est une opération propriétaire après revue des ressources. D'abord retirer `lasuite-e2e-application.yaml` et son entrée de la Kustomization racine par PR, pour que l'Application parente ne soit pas recréée. Vérifier ensuite que le namespace porte `kube-ops.dev/environment=e2e` et que les destinations des trois Applications sont toutes `e2e-lasuite`. Supprimer uniquement les Applications `e2e-personal-docs`, `e2e-personal-drive`, `e2e-personal-office` et le namespace `e2e-lasuite`. Ne jamais supprimer `lasuite`, une base ou une Application sans le préfixe `e2e-`.

Authentik conserve ses blueprints appliqués séparément de GitOps. Paul retire dans **Applications / Providers** uniquement `La Suite Docs E2E`, `La Suite Drive E2E` et leurs providers `lasuite-docs-e2e` / `lasuite-drive-e2e`, puis supprime les seuls Secrets source `oidc-e2e-lasuite--docs` et `oidc-e2e-lasuite--drive` et leurs générateurs ESO. Le retrait d'un fichier blueprint dans Git ne supprime pas automatiquement l'objet Authentik.

Les objets externes se traitent séparément avec leurs credentials dédiés : vider seulement `lasuite-e2e-docs-media`, `lasuite-e2e-drive-media` et le préfixe `s3://lasuite-e2e-cnpg-backup/lasuite-e2e/`. Les clés R2 E2E sont révoquées après vérification de leur scope fournisseur. Laisser les données de production intactes. Si les scopes R2 n'ont pas été vérifiés ou qu'une cible n'est pas exactement l'une de ces trois, arrêter sans suppression.
