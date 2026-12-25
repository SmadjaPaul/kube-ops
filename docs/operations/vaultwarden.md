# Coffre de mots de passe (Vaultwarden)

Statut au 2026-12-25 : manifestes prêts, rien en service. Restauration `NOT_TESTED`. Aucun vrai mot de passe avant
toute la liste « Avant de vraies données » et l'accord de Paul. Décision : D-2026-12-25-06. Suivi : PRD-231.

- Manifestes : `k8s/applications/tools/vaultwarden`. `base` et `database` ne dépendent d'aucun cluster ; `oke` porte le
  volume, le dossier de l'archive, le mandataire de confiance et la source des secrets.
- État : tout est dans PostgreSQL (`vaultwarden-db`). Pièces jointes et envois sont fermés, `/data` est temporaire.
- Entrée : première connexion par Authentik, réservée à un groupe. Ni inscription directe, ni page d'administration. Le mot
  de passe maître marche sans Authentik.
- Santé : `/alive` prend une connexion à la base ; base perdue = pod non prêt = alerte.

## Changer d'emplacement

Écrire un composant `homelab/` à côté de `oke/` (classe `longhorn-fast`, dossier d'archive `homelab`, magasin de secrets,
CIDR du mandataire), le citer dans `kustomization.yaml`, puis remplacer `argocd-app.oracle-a1.yaml` par `argocd-app.yaml`
sans bloc `placement`. Le reste ne change pas.

## Ordre de mise en service

1. Secrets Doppler présents (noms : `oke/external-secrets.yaml`), bucket et client Authentik créés.
2. Fusion : essai sans route (`restoreTrial`). `ContinuousArchiving=True`, une sauvegarde de base réussie.
3. Restauration prouvée hors Oracle, puis `restoreProof`. La route et l'entrée du tunnel ont leur propre PR.
4. Deux comptes de test par le SSO, seconde restauration, puis la liste ci-dessous.

## Avant de vraies données

Chaque ligne est notée ici avec sa date ; une seule absente = pas de vraie donnée.

- [ ] `RESTORE_PROOF=PASS` : la base revient entière. Cela ne prouve pas qu'un coffre s'ouvre.
- [ ] `COFFRE_RELU=PASS cluster=vaultwarden/vaultwarden-db date=AAAA-MM-JJ` : un élément chiffré, écrit avant la sauvegarde, est
  relu en clair sur la copie restaurée avec le mot de passe maître du compte de test.
- [ ] Lecture hors ligne : sur un vrai téléphone, application ouverte une fois, puis serveur arrêté (`replicas: 0` par une PR)
  et téléphone en ligne : un élément est relu. Le mode avion ne suffit pas : ici l'application joint le réseau, pas le coffre.
- [ ] Double authentification : contrôlée compte par compte avec chaque personne, le serveur ne peut pas l'imposer à tous.
- [ ] Limite d'essais : par la route publique, des mots de passe faux répétés finissent refusés pour excès d'essais, et un autre
  client se connecte encore (la limite suit la vraie adresse du client, pas celle du tunnel).
- [ ] Les lignes d'essai de la base sont retirées (schéma `essai`).

## Retour arrière

Un revert seul laisse l'application et la base en marche : Argo CD n'efface rien (`preserveResourcesOnDeletion`), les deux
places de pods et les 50 Go restent pris. Dans l'ordre :

1. Arrêter, par une PR : `replicas: 0` au Deployment, `cnpg.io/hibernation: "on"` au Cluster, `requests` du descripteur à
   70m/352Mi/1. Vérifier qu'il ne reste aucun pod : places libérées, données et archive gardées.
2. Retirer : revert de la PR d'origine. Rien ne redémarre, les objets arrêtés restent.
3. Rendre les 50 Go : supprimer le Cluster et son PVC. Irréversible, accord de Paul exigé. L'archive R2 ne se purge plus seule.

Reprise après l'étape 1 : revert de la PR d'arrêt.
