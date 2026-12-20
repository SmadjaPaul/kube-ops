# RHDH : plugin Kubernetes en lecture seule, Argo CD en attente (PLT-781)

Statut : configuration **STATIC** et contrat **CI** ; fonctionnement dans le portail **NOT_PROVEN** (aucune preuve RUNTIME).

## Ce qui est branché

| Élément | Où | Détail |
|---|---|---|
| Cluster Kubernetes `homelab` | `k8s/applications/platform/rhdh-poc/values.yaml` (`appConfig.kubernetes`) | `https://kubernetes.default.svc`, `authProvider: serviceAccount`, CA du pod, `skipTLSVerify: false`. Sans `serviceAccountToken`, le plugin relit le jeton projeté du pod. |
| ServiceAccount dédié | même fichier (`serviceAccount`) | `rhdh-poc-k8s-readonly`, jeton projeté monté. Aucun secret Kubernetes ni Doppler. |
| Droits | `k8s/infrastructure/security/rhdh-readonly/rbac.yaml` | ClusterRole `rhdh-poc-readonly` lié par des RoleBindings dans une liste fermée de namespaces (celui de `rhdh-poc` est dans `k8s/applications/platform/rhdh-poc/rolebinding.yaml` : le projet Argo `infrastructure` n'a pas ce namespace pour destination). Aucun ClusterRoleBinding. |
| Argo CD | `appConfig.argocd` | Plugin activé, **aucune instance**. |

## Droits Kubernetes accordés

Namespaces : `rhdh-poc` (le portail) et `home-assistant` (ha-config, Application `app-hassio`, seule annotation runtime d'Atlas aujourd'hui).

`get`, `list`, `watch` sur : `pods`, `services` ; `deployments`, `replicasets`, `statefulsets` ; `jobs`, `cronjobs` ; `ingresses` ; `httproutes`.

Exclus : `events`, `secrets`, `configmaps`, `pods/log`, `pods/exec`, tout verbe d'écriture, tout droit hors de ces namespaces.

## Limites connues

- Le backend Kubernetes agit avec un seul compte pour tous les utilisateurs. Tant que le RBAC RHDH (PLT-731) est inactif, tout utilisateur connecté au portail peut lire, par appel direct à l'API du portail, les objets complets de ces ressources dans ces namespaces (variables d'environnement littérales, arguments, images). Ne jamais mettre de secret en clair dans un manifeste de ces namespaces.
- La vue n'est donc pas réservée aux admins en l'état.

## Ajouter un namespace

1. Le composant doit déclarer `runtime` dans Atlas (`repos.yaml`) : application Argo CD, namespace, sélecteur.
2. Ajouter un RoleBinding vers `rhdh-poc-readonly` dans `k8s/infrastructure/security/rhdh-readonly/rbac.yaml` (chemin réservé : merge par Paul).
3. Ajouter le namespace à `ALLOWED_NAMESPACES` dans `tests/harness/rhdh-plugin-overlay-contract-test.sh`.

## Argo CD : voie future

Pas d'instance tant que PLT-731 n'est pas actif : le rôle `role:readonly` d'Argo CD (valeur de `policy.default`) donne aussi les journaux et les manifestes rendus de toutes les applications. Voie prévue, après PLT-731 et un `policy.default` resserré : un rôle Argo CD dédié (applications `get` seulement) pour un compte `rhdh`, et un Job dans le cluster qui génère et renouvelle le jeton dans un Secret, sans geste manuel ni valeur dans Git.

## Annotations d'entité (Atlas)

Atlas les génère pour les dépôts qui déclarent `runtime` dans `repos.yaml` (aujourd'hui `ha-config`). Pour un composant servi par kube-ops : `argocd/app-name`, `backstage.io/kubernetes-id`, `backstage.io/kubernetes-namespace`, `backstage.io/kubernetes-label-selector`. À ajouter côté Atlas, puis un RoleBinding ici.

## Preuves attendues (RUNTIME)

1. `auth can-i list pods --as=system:serviceaccount:rhdh-poc:rhdh-poc-k8s-readonly -n home-assistant` répond `yes` ; `-n kube-system`, `get secrets`, `get configmaps`, `list events`, `get pods/log` répondent `no`.
2. Une entité annotée affiche ses pods dans l'onglet Kubernetes.
