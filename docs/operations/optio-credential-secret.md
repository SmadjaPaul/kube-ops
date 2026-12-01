# Optio : la clé `OPTIO_CREDENTIAL_SECRET` lisible dans la spécification des pods (PLT-693)

## Conclusion

Optio 0.26.4 écrit `OPTIO_CREDENTIAL_SECRET` **en valeur littérale** dans la spécification des pods
qu'il crée dans le namespace `optio` (cluster `homelab`) : cette clé ouvre le point d'entrée interne
`/api/internal/git-credentials` de l'API, donc un jeton d'installation GitHub **en écriture** sur le
dépôt du pod. Toute identité qui lit ces pods lit la clé. Constat STATIC : `POD_ENV_KEYS` et
`env.value` (`apps/api/src/services/repo-pool-service.ts` et `k8s-workload-service.ts`) ; clé =
`sha256("{OPTIO_ENCRYPTION_KEY}:credential-secret")` (`credential-secret-service.ts`). Aucune valeur
n'a été lue.

kube-ops ferme l'exposition par le chemin de lecture des agents (`scripts/kubectl-ro.sh`) : dans le
namespace `optio` (ou avec `--all-namespaces`), les sorties qui peuvent porter une valeur sont
refusées (`-o yaml`, `-o jsonpath`, `-o custom-columns`, `-o go-template`, `describe`) et `-o json`
est nettoyé par `scripts/lib/optio-env-strip.jq` (noms de variables et références `valueFrom`
lisibles, valeurs retirées). Test statique : `tests/agent-guard/optio-credential-secret-test.sh` ;
preuve runtime : `scripts/optio/credential-secret-exposure-proof.sh` (verdict `EXPOSURE=`).

**Résiduel, décision de Paul** : le droit RBAC brut. L'identité de lecture des agents
`system:serviceaccount:agent-operator:agent-operator` est liée au rôle intégré `view` cluster-wide
(`ClusterRoleBinding agent-operator-view`) : `kubectl auth can-i get pods -n optio` répond encore
`yes`. Le filtre du chemin de lecture est une seconde barrière, pas la première. Aucun correctif
amont n'existe (v0.26.9, dernière version, écrit toujours la valeur en clair).

Consigne immédiate : ne jamais lancer `get pods -o yaml|json` sur le namespace `optio`, lire des
champs nommés seulement, ne jamais afficher la valeur.

## Qui lit ces spécifications

| Identité | Droit | Effet |
|---|---|---|
| `system:serviceaccount:agent-operator:agent-operator` (lecture des agents, `scripts/kubectl-ro.sh`) | `view` cluster-wide (`agent-operator-view`, `k8s/infrastructure/security/agent-operator/rbac.yaml`) | lit la spécification brute : la clé |
| `system:serviceaccount:argocd:agent-operator` (`oracle-a1`) | idem (`k8s/clusters/oracle-a1/agent-operator/rbac.yaml`) | même droit |
| Argo CD | administrateur | lit tout, y compris les pods créés à l'exécution (hors Git) |
| ServiceAccount de l'API Optio | propriétaire des pods qu'elle crée | connaît déjà la clé |

Vérification, sans lire de valeur (identité de l'agent) : `kubectl auth can-i get pods -n optio`,
`kubectl auth can-i list pods --all-namespaces`.

## Ce qui reste ouvert

- **Droit `view` cluster-wide** (Paul, chemin réservé `k8s/infrastructure/security/`) : remplacer
  `agent-operator-view` par un `RoleBinding` `view` **par namespace**, `optio` exclu ; RBAC n'a pas
  de règle de refus, donc ~75 RoleBinding (hors budget de ce ticket), à rejouer à chaque nouveau
  namespace, sinon le namespace devient invisible pour les agents (`get pods -A` sert à
  `scripts/runtime-inventory.sh` et `scripts/cluster-reality.sh`).
- **Correctif amont** (Optio) : la clé doit venir d'un `valueFrom.secretKeyRef` et non d'une valeur
  littérale ; v0.26.9 (dernière version) écrit toujours la valeur en clair.
- **Rotation de la clé** (Paul) : ci-dessous.

## Rotation de la clé

`OPTIO_CREDENTIAL_SECRET` est dérivée de `OPTIO_ENCRYPTION_KEY`, la racine de chiffrement de l'API
(Secret `optio-app`, `k8s/applications/platform/optio/externalsecrets.yaml`, clé Doppler
`APP_OPTIO_ENCRYPTION_KEY`). **Rotation recommandée : `OPTIO_ENCRYPTION_KEY`** — la valeur dérivée
change, l'ancienne est refusée (fermeture au refus). Geste amont : `kubectl exec -n optio
deploy/optio-api -- tsx scripts/rotate-encryption-key.ts --dry-run` puis sans `--dry-run` (runbook
amont `docs/cryptography.md`) : sans ce re-scellage, les données chiffrées de la base deviennent
illisibles. Les pods d'agents déjà créés portent l'ancienne valeur : ils doivent être recréés pour
porter la nouvelle (entre les deux, leurs opérations Git échouent). **La rotation de la seule clé
privée de l'App GitHub ne suffit pas** : la clé lue reste valide et peut faire servir un nouveau
jeton. Geste opérateur (Doppler + `kubectl exec`), hors Git.

## Preuve

STATIC : `tests/agent-guard/optio-credential-secret-test.sh` (échoue sans le garde-fou), dans ce PR.
RUNTIME : `bash scripts/optio/credential-secret-exposure-proof.sh --cluster homelab`, avec l'identité
`agent-operator` (pas l'opérateur) : jeton court (24 h), renouvelé par une tâche launchd sur le Mac
de Paul (`docs/operations/agent-operator-token-renewal.md`).
