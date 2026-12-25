# Coffre de mots de passe (Vaultwarden)

Statut au 2026-12-25 : manifestes prêts, rien en service. Restauration `NOT_TESTED`. Aucun vrai mot de passe avant la
ligne `RESTORE_PROOF=PASS` et l'accord de Paul. Suivi : PRD-231.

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
4. Deux comptes de test, seconde restauration, puis seulement de vraies données.

## Retour arrière

Retirer `argocd-app.oracle-a1.yaml` : Argo CD n'efface rien (`preserveResourcesOnDeletion`). La base et son volume restent ;
les supprimer est irréversible et demande l'accord de Paul. L'archive R2 garde 14 jours.
