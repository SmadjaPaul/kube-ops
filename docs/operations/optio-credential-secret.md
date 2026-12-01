# Optio : la clé `OPTIO_CREDENTIAL_SECRET` lisible dans la spécification des pods (PLT-693)

## Conclusion

Optio 0.26.4 écrit `OPTIO_CREDENTIAL_SECRET` **en valeur littérale** dans la spécification des pods
d'agents qu'il crée dans le namespace `optio` (cluster `homelab`). Le même gabarit est porté par les
StatefulSets `optio-repo-*` et par leurs ControllerRevisions. Toute identité qui lit ces objets lit la
clé. Aucune valeur n'a été lue pour établir ce constat (projections de noms et de booléens seulement).

**Nature de la clé : une clé par portée, pas une clé globale.** Dans les pods,
`OPTIO_CREDENTIAL_SECRET = gitCredentialKey(scope)` = HMAC-SHA256(`OPTIO_ENCRYPTION_KEY`,
`"git-credentials:v1:" + scope`), où la portée est `{workspaceId, ownerUserId, repo}`
(`apps/api/src/services/git-access-env.ts`, v0.26.4). Une clé lue permet d'appeler
`/api/internal/git-credentials` pour **sa** portée et d'obtenir un jeton d'installation GitHub App
limité au dépôt de cette portée, re-mintable tant que `OPTIO_ENCRYPTION_KEY` ne change pas et que le
propriétaire reste membre de l'espace de travail. Une requête non portée est refusée sauf si
`OPTIO_ALLOW_LEGACY_GIT_CREDENTIALS=1` (absent de `optio-api`, constat RUNTIME du 2026-12-01).

## Chemin de lecture des agents (`scripts/kubectl-ro.sh`)

Liste d'autorisation **fail-closed** pour `get`, `describe` et `events`, dès que la portée peut
inclure `optio` : `-n optio` sous toute forme (`-noptio`, `-n=optio`, `--namespace[=]optio`, plusieurs
`-n`), `-A` / `--all-namespaces[=…]` (y compris `--all_namespaces`), ou namespace implicite (contexte
du kubeconfig, `POD_NAMESPACE` en mode in-cluster) sauf ressources de portée cluster connues
(`nodes`, `namespaces`, `crd`…). Quelle que soit la ressource (pods, StatefulSets,
ControllerRevisions, `all`, noms qualifiés, casse quelconque) :

- admis : tableau, `-o wide`, `-o name` ; `-o json` seulement à travers
  `scripts/lib/optio-env-strip.jq`, qui retire toute valeur littérale de toute clé `env` à toute
  profondeur (listes, gabarits, `.data` des ControllerRevisions) et l'annotation
  `last-applied-configuration` ; noms de variables et références `valueFrom` restent lisibles ;
- refusé (code 64) : `describe`, `--template`, `-o yaml|jsonpath|go-template|custom-columns|…`,
  `--sort-by` autre qu'un chemin simple, toute option inconnue (pour que l'analyse de la portée soit
  celle de kubectl), `--`. `--raw` reste borné au proxy Prometheus/Loki.

Hors de cette portée (namespace explicite autre que `optio`), rien ne change.
Test : `tests/agent-guard/optio-credential-secret-test.sh` (un cas par contournement relevé en revue).

## Qui lit ces spécifications (RBAC, premier niveau)

| Identité | Droit | Effet |
|---|---|---|
| `system:serviceaccount:agent-operator:agent-operator` (agents, `kubectl-ro.sh`) | `view` cluster-wide (`agent-operator-view`) | lit la spécification brute : les clés de toutes les portées |
| Opérateur (`KUBECTL_RO_IDENTITY=operator`) | administrateur | tout |
| Runners CI `arc-runners-kube-ops/kube-ops-post-merge`, `arc-runners-agent-harness/incident-sentinel` | get/list pods (et sts, jobs pour le second) | lisent la spécification brute |
| Contrôleurs (Argo CD, Kyverno, Velero, Trivy, Reloader, KEDA…) | lecture large | par conception |
| Pods d'agents Optio (SA `optio-agent`, sans jeton monté) | aucun | détiennent déjà la clé de leur propre portée |

Vérification sans lire de valeur, avec l'identité agent : `kubectl auth can-i get pods -n optio`,
`kubectl auth can-i list pods --all-namespaces`.

## Ce qui reste ouvert

- **RBAC `view` cluster-wide de agent-operator** (Paul, chemin réservé
  `k8s/infrastructure/security/`) : tant qu'il existe, le filtre du wrapper est la seule barrière
  pour un agent qui passe par lui ; un appel `kubectl` direct avec ce jeton lit tout. RBAC n'a pas de
  règle de refus : exclure `optio` implique des RoleBindings par namespace et la perte de `-A` sur
  les ressources namespacées (voir la PR RBAC liée à PLT-693).
- **Correctif amont** (Optio) : `valueFrom.secretKeyRef` par pod au lieu d'une valeur littérale.
- **Rotation** : ci-dessous.

## Rotation de la clé

La clé d'une portée est dérivée de `OPTIO_ENCRYPTION_KEY` (Secret `optio-app`, clé Doppler
`APP_OPTIO_ENCRYPTION_KEY`) : **seule la rotation de `OPTIO_ENCRYPTION_KEY`** invalide les clés déjà
lues, pour toutes les portées. La rotation de la clé privée de l'App GitHub ne suffit pas (une clé
lue fait servir un nouveau jeton). Re-scellage amont obligatoire (`scripts/rotate-encryption-key.ts`,
`--dry-run` d'abord, runbook amont `docs/cryptography.md`), puis recréation des pods d'agents.
À faire **après** la fermeture du chemin de lecture (sinon les nouvelles clés sont lisibles de la même
façon). Geste opérateur (Doppler + `kubectl exec`), hors Git.

## Preuve

STATIC : `tests/agent-guard/optio-credential-secret-test.sh`.
RUNTIME : `bash scripts/optio/credential-secret-exposure-proof.sh --cluster homelab`, identité
`agent-operator` : `EXPOSURE=PARTIAL` tant que `view` cluster-wide existe, `EXPOSURE=CLOSED` après la
restriction RBAC.
