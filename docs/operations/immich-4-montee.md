# Montée d'Immich 3.4.3 vers 4.0.1 (préparation)

Statut au 28/12/2026 : essai local `PASS`, exécution par GitOps autorisée par le propriétaire (« oui monte Immich en
4.0.1 »).

Écarts acceptés pour cette exécution, faite sans accès en écriture au cluster :

- Pas de restauration d'un échantillon de photos (préalable 3) : `NOT_TESTED`. Le propriétaire, seul vrai utilisateur,
  garde ses photos en local.
- Pas de dump local ni d'arrêt du serveur avant la montée (étape 3) : le retour passe par la sauvegarde CNPG prise
  juste avant (`immich-postgresql-avant-v4-20261228`, avec ses WAL) ou par restic. Un envoi fait entre cette
  sauvegarde et la montée n'est couvert que par les WAL.
- La sauvegarde à la demande est un manifeste (`immich-server/database-avant-v4-backup.yaml`), pas une commande.

La base et les photos sont irremplaçables. La migration de base est **sans retour** : Immich 3.4.3 refuse de démarrer
sur une base passée par 4.x (`corrupted migrations … Downgrades are not supported`). Le seul retour est la
restauration de la base prise juste avant.

## Ce qui touche notre installation

| Sujet | Constat | Action |
| --- | --- | --- |
| PostgreSQL 17.7 (CNPG) | Accepté (`>=14`). PostgreSQL 19 est facultatif. | Aucune. |
| VectorChord >= 0.4 | Ne nous concerne pas : l'image CNPG porte pgvector 0.8.1, encore accepté (`>=0.7 <2`). | Aucune. Ne pas changer d'image de base en même temps. |
| Vecteurs | Au premier démarrage, `smart_search` et `face_search` passent de `vector` à `halfvec` et les index HNSW sont refaits. | Compter ce temps dans la coupure. |
| Migrations | 13 nouvelles. `api_key` et les colonnes lues de `user` ne changent pas. Un droit `asset.replace` est retiré des clés. | Aucune. |
| `mes_applications.synchroniser` | Rejouée sur la base migrée : droits, inscription et rotation passent. | Aucune. |
| `conso.releve()` | Recréée sur la base migrée : passe. | Aucune. |
| Passerelle MCP (`photos`, `photos-albums`) | Mêmes champs sur 4.0.1 : `assets.items`, `nextPage`, albums, personnes, lieux, création d'album. `page` est déprécié (`cursor`), à traiter avant Immich 5. | Libellé de version seulement. |
| immich-mcp (agent personnel) | **0.4.2 casse** sur 4.0.1 (`search_photo_metadata` : `total` absent). 0.5.0 passe sur 3.4.3 et 4.0.1. | Monter 0.5.0 d'abord. |
| TREK 5.3.0 | Recherche, albums, envoi avec `deviceId` : acceptés par 4.0.1 (appels rejoués, pas TREK lui-même). | Contrôle après montée. |
| Fichier de configuration | Accepté sans erreur. Les clés absentes du fichier peuvent désormais venir de la base : d'anciens réglages peuvent réapparaître. | Contrôle après montée. |
| Helmet | Activé par défaut (CSP, HSTS, anti-iframe). Les tuiles `tiles.immich.cloud` restent permises. | Contrôler la carte. |
| `/cache` du serveur | Facultatif : les données de géocodage sont dans l'image. | Aucune. |
| Machine learning | Modèles en révision `v2` par défaut, retéléchargés (cache `emptyDir`). | Contrôler une recherche par contenu ; repli : `MACHINE_LEARNING_MODEL_REVISION=main`. |
| Redis, routes, restic, sauvegarde CNPG | Aucun changement requis. | Aucune. |
| Applications mobiles | Le serveur 4 refuse les applications 2.x. Les applications 4.x acceptent un serveur 3 ou 4. | Voir « Gestes ». |

## Préalables (le jour même, avant tout merge)

1. Lire les notes du dernier correctif 4.x. S'il n'est plus 4.0.1, changer les digests et rejouer l'essai.
2. Vérifier que la dernière sauvegarde restic `immich-postgres` et `immich-files` date de moins de 24 h, et que la
   dernière maintenance porte `step=dry-restore tag=immich-postgres PASS` et le même pour `immich-files`. Sinon :
   `just kubectl -n immich create job --from=cronjob/immich-restic-backup avant-v4`, puis
   `just kubectl -n immich create job --from=cronjob/immich-restic-maintenance controle-v4`.
3. Restaurer un échantillon de photos hors production (dépôt restic `immich/`, lecture seule) et les ouvrir :
   la maintenance compare des empreintes, elle ne montre pas qu'une photo s'ouvre.
4. Sauvegarde CNPG à la demande, puis attendre `completed` :

   ```bash
   just kubectl -n immich apply -f - <<'YAML'
   apiVersion: postgresql.cnpg.io/v1
   kind: Backup
   metadata: {name: immich-avant-v4, namespace: immich}
   spec:
     cluster: {name: immich-postgresql}
     method: plugin
     pluginConfiguration: {name: barman-cloud.cloudnative-pg.io, parameters: {barmanObjectName: immich-r2-store}}
   YAML
   ```

5. Vérifier la place : volume de base 15 Gi, WAL 20 Gi, au moins la moitié libre.
6. Noter le nombre de photos, vidéos, albums et personnes (page d'administration).

## Ordre

1. **PR A, sans coupure** : immich-mcp 0.5.0 (`k8s/applications/media/immich/mcp.yaml`). Vérifier une recherche de
   l'agent. La passerelle n'admet que ses quatre outils : les nouveaux outils de 0.5.0 restent fermés.
2. **Fenêtre** annoncée aux proches, hors 22:00 (restic) et dimanche 03:00 (sauvegarde CNPG).
3. **Dump local juste avant** (contient des données personnelles : disque chiffré, à supprimer après 15 jours).
   Pour qu'aucun envoi ne se perde, mettre d'abord `replicas: 0` sur `immich-server` par PR, puis :

   ```bash
   just kubectl -n immich exec immich-postgresql-1 -c postgres -- pg_dump -Fc immich > immich-3.4.3.dump
   pg_restore --list immich-3.4.3.dump | head
   ```

   Vérifier que `immich-postgresql-1` est bien le primaire.
4. **PR B** : serveur et machine learning en 4.0.1 ensemble (digests), `replicas: 1`, test
   `immich-assistant-test.sh`, version des deux OpenAPI. Ne pas merger la PR majeure de Renovate : la règle de lot
   Immich ne couvre que `minor` et `patch`, serveur et ML pourraient monter séparément.
5. Suivre le démarrage : `just kubectl -n immich logs -f statefulset/immich-server`. Ne pas tuer le pod pendant les
   migrations (sonde de démarrage : 30 min).

Coupure estimée : 5 à 15 min. **Non mesurée sur la vraie taille** : sur la copie d'essai (quelques fichiers) le
serveur répond en moins de 10 s.

Le contrôle post-merge n'annule pas seul une application avec volume (`stateful_app_no_auto_revert`). Ne jamais
revenir par un simple `git revert` : le serveur 3.4.3 bouclerait en erreur.

## Vérifications

- `just verify-delivery homelab immich` ; `/api/server/version` rend 4.0.1 ; journal « No schema drift detected ».
- Connexion SSO web et mobile, envoi d'une photo et d'une vidéo, lecture d'anciennes photos, carte, personnes,
  recherche par contenu (réveille le ML).
- Mêmes totaux qu'avant.
- Administration, réglages : aucune valeur venue de la base qui surprend (`/api/admin/config/fields`).
- Jobs `immich-assistant-grants` et `immich-conso-releve` réussis, CronJob `immich-assistant` vert.
- « Mes photos », « Mes albums », agent personnel, photos dans un journal TREK.
- Sauvegarde restic et CNPG du soir réussies.

## Retour arrière réel

Décision de Paul (la base est détruite puis restaurée). Les photos envoyées après la montée disparaissent de la base :
leurs fichiers restent sur le volume, les téléphones les renvoient. Ne pas les supprimer des téléphones avant la
validation.

1. PR : images 3.4.3 (digests précédents) et `replicas: 0` (Argo `selfHeal` annule un `scale` manuel).
2. Après `Synced` et aucun pod `immich-server` :

   ```bash
   just kubectl -n immich exec immich-postgresql-1 -c postgres -- psql -d postgres -v ON_ERROR_STOP=1 \
     -c 'DROP DATABASE immich WITH (FORCE)' -c 'CREATE DATABASE immich OWNER immich'
   just kubectl -n immich exec -i immich-postgresql-1 -c postgres -- \
     pg_restore -d immich --exit-on-error < immich-3.4.3.dump
   ```

3. PR : `replicas: 1`. Vérifier les totaux et la connexion.

Sans dump local : snapshot restic `immich-postgres` de la veille, ou restauration CNPG à un instant donné dans un
nouveau cluster (`bootstrap.recovery`, plus long, non essayé ici).

## Gestes du propriétaire et des proches

- Avant : mettre à jour l'application Immich de chaque téléphone (3.x au moins ; 4.x convient aussi). Une application
  2.x ne se connectera plus.
- Pendant la fenêtre : ne pas envoyer de photos (elles repartent après).
- Après : ouvrir l'application, vérifier que la sauvegarde reprend ; se reconnecter si elle le demande.
- Propriétaire : ne pas activer « FUTO Backups » (nouveau service payant à terme).

## Essai local (28/12/2026)

PostgreSQL `ghcr.io/cloudnative-pg/postgresql:17.7` (pgvector 0.8.1), Redis, images officielles
`immich-server:v3.4.3` et `v4.0.1`, fichier de configuration du dépôt (secrets factices), rôle propriétaire non
superutilisateur.

| Contrôle | Résultat |
| --- | --- |
| Base 3.4.3 peuplée (4 fichiers, albums, personne, vecteurs, clés) puis démarrage 4.0.1 | `PASS` |
| SQL `synchroniser` et `conso` sur la base migrée | `PASS` |
| Appels de la passerelle avec les clés calculées, envoi façon TREK | `PASS` |
| immich-mcp 0.4.2 sur 4.0.1 | `FAIL` |
| immich-mcp 0.5.0 sur 3.4.3 et 4.0.1 | `PASS` (hors recherche par contenu) |
| 3.4.3 sur la base migrée | `FAIL` attendu |
| Recréation de la base depuis le dump puis 3.4.3 | `PASS` |
| Tests `immich-assistant`, contrat passerelle, KEDA ML, conso, `mise run check` | `PASS` |
| Machine learning 4.0.1, recherche par contenu | `NOT_TESTED` |
| Applications mobiles, SSO, TREK réel, carte, durée sur la vraie bibliothèque | `NOT_TESTED` |

## Envoi en morceaux (gros fichiers)

Le serveur 4.0.x expose `/api/uploads` (envoi reprenable, marqué `alpha`). **Aucun client officiel ne l'utilise** :
ni le web, ni le mobile, ni le CLI de `v4.0.1`, ni `main` au 26/12/2026 ; ils envoient toujours `/api/assets` en une
requête. La montée ne règle donc pas la limite de taille du tunnel.

À revoir vers le 12/01/2027 (aucune ligne = toujours pas utilisé) :

```bash
d=$(mktemp -d) && git clone -q --depth 1 https://github.com/immich-app/immich.git "$d" &&
  grep -rnE 'startUpload\(|resumeUpload\(|/uploads[/'"'"'"`]' "$d/web/src" "$d/mobile/lib" "$d/packages/cli/src" \
    "$d/mobile/android/app/src" "$d/mobile/ios/Runner"
```
