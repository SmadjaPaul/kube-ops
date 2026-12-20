# RHDH : plugins Kubernetes et Argo CD en lecture seule (PLT-781)

Statut : configuration **STATIC** et contrat **CI** ; fonctionnement dans le portail **NOT_PROVEN** (aucune preuve RUNTIME, aucun accès cluster utilisé pour écrire cette page).

## Ce qui est branché

| Élément | Où | Détail |
|---|---|---|
| Cluster Kubernetes `homelab` | `k8s/applications/platform/rhdh-poc/values.yaml` (`appConfig.kubernetes`) | `https://kubernetes.default.svc`, `authProvider: serviceAccount`, CA du pod, `skipTLSVerify: false`. Sans `serviceAccountToken`, le plugin relit le jeton projeté du pod à chaque appel. |
| ServiceAccount dédié | même fichier (`serviceAccount`) | `rhdh-poc-k8s-readonly`, jeton projeté monté. Aucun secret Kubernetes ni Doppler. |
| Droits | `k8s/infrastructure/security/rhdh-readonly/rbac.yaml` | ClusterRole `rhdh-poc-readonly` et ClusterRoleBinding vers le seul ServiceAccount ci-dessus. |
| Instance Argo CD `homelab` | `appConfig.argocd` | `http://argocd-server.argocd.svc.cluster.local`, jeton lu dans `ARGOCD_AUTH_TOKEN` (Secret optionnel `rhdh-poc-argocd`). |
| Compte Argo CD `rhdh` | `k8s/infrastructure/controllers/argocd/values.yaml` | `accounts.rhdh: apiKey` (pas de connexion), `g, rhdh, role:readonly`. |
| Réseau | `k8s/infrastructure/network/policies/argocd/allow-argocd-access.yaml` | Entrée 8080 d'`argocd-server` depuis les pods RHDH. Le portail n'a aucune politique de sortie : l'API Kubernetes lui est déjà ouverte. |

## Droits Kubernetes accordés

`get`, `list`, `watch`, sur tout le cluster, pour : `pods`, `services`, `events` ; `deployments`, `replicasets`, `statefulsets` (apps) ; `jobs`, `cronjobs` (batch) ; `ingresses` (networking.k8s.io) ; `httproutes` (gateway.networking.k8s.io).

Exclus : `secrets`, `configmaps`, `pods/log`, `pods/exec`, tout verbe d'écriture, metrics-server. `kubernetes.objectTypes` ne demande pas les configmaps au plugin. Les pods exposent les variables d'environnement écrites en clair dans les manifestes.

## Limites connues

- `policy.default` d'Argo CD vaut déjà `role:readonly` : le compte `rhdh` lit donc toutes les applications (et les journaux), comme `argocd-mcp`. Le restreindre à `app-rhdh-poc` (fixture `argocd-rbac-proposal.yaml`) masquerait les autres applications et exigerait de changer ce défaut : hors de cette PR.
- Le backend Kubernetes agit avec un seul compte pour tous les utilisateurs : aucune filtration par identité. Réserver la vue aux rôles admin dépend du RBAC RHDH (PLT-731, **inactif**) ; en l'état, tout utilisateur qui se connecte au portail voit la vue.
- Sans le Secret `rhdh-poc-argocd`, le plugin Argo CD répond 401 (jeton de repli non secret) ; le reste du portail démarre.

## Geste de Paul : générer le jeton Argo CD (hors Git)

Après le merge et le sync d'Argo CD (le compte `rhdh` doit exister) :

```bash
argocd account generate-token --account rhdh --expires-in 2160h \
  | tr -d '\n' \
  | just kubectl -n rhdh-poc create secret generic rhdh-poc-argocd --from-file=ARGOCD_AUTH_TOKEN=/dev/stdin
just kubectl -n rhdh-poc rollout restart deployment/rhdh-poc-developer-hub
```

Le jeton n'est ni affiché ni copié. Renouvellement : avant l'échéance de 90 jours, même commande avec `kubectl delete secret` puis création. Retrait : supprimer le Secret, puis `argocd account delete-token`.

## Preuves attendues (RUNTIME)

1. `just kubectl auth can-i list pods --as=system:serviceaccount:rhdh-poc:rhdh-poc-k8s-readonly -A` répond `yes` ; `get secrets`, `get configmaps`, `delete pods`, `create pods/exec` répondent `no`.
2. Une entité annotée affiche ses pods dans l'onglet Kubernetes et son application dans l'onglet Argo CD.
3. Avec le jeton du compte `rhdh`, `argocd app sync` et `argocd app delete` sont refusés (`PermissionDenied`) ; `argocd app list` réussit.

## Annotations d'entité (Atlas)

Atlas ne les génère que pour les dépôts qui déclarent `runtime` dans `repos.yaml` (aujourd'hui `ha-config`). Pour un composant servi par kube-ops, il faut `argocd/app-name` (nom d'Application, `app-<nom>`), `backstage.io/kubernetes-id`, `backstage.io/kubernetes-namespace` et `backstage.io/kubernetes-label-selector`. À ajouter côté Atlas (`runtime` dans `repos.yaml`), pas ici.
