# Golden path : donner un secret à une application

Créer, livrer et renouveler un secret d'application sans jamais écrire sa valeur. Retour à la [page d'entrée](../golden-paths.md). Détail et cas particuliers : [secrets générés](../operations/secrets-generated-runbook.md), classes dans la [spec, section 4.1](../architecture/secrets-migration-spec.md).

## Choisir

| Besoin | Où naît la valeur | Livraison à l'application |
|---|---|---|
| Mot de passe d'un rôle PostgreSQL de la base partagée | générateur `Password`, namespace `databases`, source `pg-<ns>` | `ExternalSecret`, store `k8s-databases` |
| Secret client OIDC (connexion Authentik) | générateur `Password`, namespace `auth`, source `oidc-<ns>` | `ExternalSecret`, store `k8s-auth` |
| Clé de session ou secret partagé entre pods du même namespace | générateur `Password`, namespace de l'application | aucune copie |
| Clé qui chiffre une donnée enregistrée | OpenTofu, puis Doppler | `ExternalSecret`, store `doppler-cluster` |
| Jeton d'un service externe | Doppler | `ExternalSecret`, store `doppler-cluster` |

En cas de doute, traiter le secret comme une clé qui chiffre une donnée : il ne se génère pas dans le cluster.

## Écrire

1. Aperçu : `bash scripts/scaffold-app-secrets.sh APP --namespace NS` avec `--pg-shared`, `--oidc CLIENT_ID` ou `--local-key USAGE`. Le script affiche des noms, jamais de valeur.
2. Relire l'aperçu, puis relancer avec `--write`.
3. Exemple réel : `k8s/applications/catalog/postmill`.
4. Test : `mise run check`, puis `kustomize build --enable-helm` sur chaque dossier touché.

## Prouver

`bash scripts/kubectl-ro.sh get externalsecret -n <ns>` : `Ready=True`. Puis un résultat fonctionnel, par exemple une connexion réussie. Ne jamais lire ni afficher la valeur.

## Renouveler et revenir en arrière

- Renommer la source `ExternalSecret` et garder `target.name` : une nouvelle valeur est créée. Règles de nommage : [secrets générés](../operations/secrets-generated-runbook.md).
- Ajouter une clé à une source déjà créée ne fait rien : créer une autre source.
- Un revert ne rend pas l'ancienne valeur.
