# Postiz : restaurer la clé `JWT_SECRET` (PLT-873)

La clé (Secret `postiz-runtime`, namespace `postiz`) signe les sessions et chiffre les jetons des comptes connectés, stockés en base. Elle est générée **une seule fois** dans le cluster par External Secrets (`CreatedOnce`, `Orphan`, `immutable`). **Sa seule copie est la sauvegarde Velero** `velero-daily-postiz` (quotidienne, conservée 14 jours). Ne jamais afficher sa valeur.

Comportement d'ESO 2.14.0 (lu dans le code, non éprouvé sur le cluster) :

| Situation | Effet |
| --- | --- |
| Resynchronisation, redémarrage d'ESO, changement de la spec | rien (statut déjà rempli) |
| Secret supprimé, ExternalSecret présent | **pas** recréé ; le pod Postiz ne redémarre plus |
| ExternalSecret recréé, Secret présent | la valeur est conservée (`immutable`) |
| ExternalSecret recréé, Secret absent (namespace reconstruit, cluster neuf) | **nouvelle** clé : les jetons en base deviennent illisibles |

Les commandes s'exécutent depuis homelab-infra. Ce sont des écritures réservées à l'opérateur. Procédure **non testée**.

1. Choisir une sauvegarde `Completed` **antérieure à la perte** :
   `just kubectl -n velero get backups.velero.io -l velero.io/schedule-name=velero-daily-postiz`
2. Seulement si une **mauvaise** clé a déjà été générée, supprimer le Secret (il est immuable et Velero n'écrase pas un objet existant) :
   `just kubectl -n postiz delete secret postiz-runtime`
   ESO ne le recrée pas tant que l'ExternalSecret garde son statut.
3. Restaurer les Secrets du namespace (les Secrets existants sont ignorés) : créer, avec `just kubectl create -f <fichier>`,

   ```yaml
   apiVersion: velero.io/v1
   kind: Restore
   metadata: { generateName: postiz-jwt-, namespace: velero }
   spec:
     backupName: <sauvegarde choisie>
     includedNamespaces: [postiz]
     includedResources: [secrets]
   ```

4. Redémarrer Postiz (`just kubectl -n postiz rollout restart deployment/postiz`) et vérifier qu'un compte déjà connecté publie ou se rafraîchit sans reconnexion.

**Cluster neuf** : faire l'étape 3 **avant** qu'Argo CD ne crée l'application `app-postiz`. Sinon, suivre la procédure à partir de l'étape 1.

Sans sauvegarde : la clé est perdue. Il faut supprimer l'ExternalSecret et le Secret pour en générer une nouvelle, puis reconnecter chaque compte social.
