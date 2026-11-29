# Argo CD : état réel avant migration (PLT-585)

Relevé du 2026-11-29, 17:05 à 17:08 UTC. Clusters `homelab` et `oracle-a1`. Photo datée : relire le cluster avant toute migration.

## Conclusion

- `apps-*` (homelab) : 11 Applications, aucun finalizer. `oracle-a1` n'a aucune Application `apps-*`.
- `infra-*` : `infra-security` et `infra-storage` (homelab) portent chacun deux finalizers PreDelete, expliqués ci-dessous. Les autres n'en ont aucun, sur les deux clusters.
- Aucune Application des deux clusters ne porte `resources-finalizer.argocd.argoproj.io` (cascade de suppression).
- Selon le critère du ticket (« si l'un reste, le lot B3 est bloqué »), B3 reste bloqué à la lettre. Les deux finalizers ne touchent pas l'ApplicationSet `apps` : ils bloquent la migration `infra-*` de `infra-security` et `infra-storage`.
- L'ApplicationSet `apps` existe déjà et génère 39 Applications `app-*` sur homelab et 1 sur `oracle-a1`. Le critère « 0 app-\* » de PLT-588 n'est plus applicable.
- Sauvegardes : des volumes ont une sauvegarde ancienne ou aucune. Voir « Écarts de sauvegarde ».

## Méthode

Lecture seule par `scripts/kubectl-ro.sh get ... -A -o json` avec l'identité `agent-operator`. Aucune mutation. Aucun Secret lu.

## Finalizers des Applications `apps-*` et `infra-*`

### homelab (36)

| Application | Propriétaire | Sync | Santé | Finalizers |
|---|---|---|---|---|
| `apps-arc-agent-harness-agents` | - | Synced | Healthy | aucun |
| `apps-arc-agent-harness-ci` | - | Synced | Healthy | aucun |
| `apps-arc-agent-harness-sentinel` | - | Synced | Healthy | aucun |
| `apps-arc-factory-ci` | - | Synced | Healthy | aucun |
| `apps-arc-factory-ci-light` | - | Synced | Healthy | aucun |
| `apps-arc-ha-config-ci` | - | Synced | Healthy | aucun |
| `apps-arc-homelab-iac-pilot` | - | Synced | Healthy | aucun |
| `apps-arc-homelab-infra-ci` | - | Synced | Healthy | aucun |
| `apps-arc-kube-ops-ci` | - | Synced | Healthy | aucun |
| `apps-arc-kube-ops-pr-ci` | - | Synced | Healthy | aucun |
| `apps-arc-website-ci` | - | Synced | Healthy | aucun |
| `infra-arc-controller` | - | Synced | Healthy | aucun |
| `infra-auth` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-controllers` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-database` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-github-actions-arc` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-github-actions-arc-agent-harness` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-github-actions-arc-ha-config` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-github-actions-arc-homelab-iac-pilot` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-github-actions-arc-homelab-infra` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-github-actions-arc-kube-ops` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-github-actions-arc-kube-ops-pr` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-github-actions-arc-website` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-monitoring-alloy` | - | Synced | Healthy | aucun |
| `infra-monitoring-blackbox` | - | Synced | Healthy | aucun |
| `infra-monitoring-hubble` | - | Synced | Healthy | aucun |
| `infra-monitoring-loki` | - | Synced | Healthy | aucun |
| `infra-monitoring-prometheus-stack` | - | Synced | Healthy | aucun |
| `infra-monitoring-proxmox-updates-backlog` | - | Synced | Healthy | aucun |
| `infra-monitoring-scrape-targets` | - | Synced | Healthy | aucun |
| `infra-monitoring-tempo` | - | Synced | Healthy | aucun |
| `infra-network` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-previews` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-root` | - | OutOfSync | Healthy | aucun |
| `infra-security` | ApplicationSet `infrastructure` | Synced | Healthy | `pre-delete-finalizer.argocd.argoproj.io`, `pre-delete-finalizer.argocd.argoproj.io/cleanup` |
| `infra-storage` | ApplicationSet `infrastructure` | Synced | Healthy | `pre-delete-finalizer.argocd.argoproj.io`, `pre-delete-finalizer.argocd.argoproj.io/cleanup` |

### oracle-a1 (15)

| Application | Propriétaire | Sync | Santé | Finalizers |
|---|---|---|---|---|
| `infra-agent-operator` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-agent-token-renewer` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-arc-controller` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-arc-runner` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-baseline` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-cert-manager` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-cilium` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-cloudflared` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-cnpg-barman-plugin` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-cnpg-cluster` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-cnpg-operator` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-external-secrets` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-guardrails` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-netbird-router` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |
| `infra-observability` | ApplicationSet `infrastructure` | Synced | Healthy | aucun |

### Finalizers restants : explication

Noms : `pre-delete-finalizer.argocd.argoproj.io` et `pre-delete-finalizer.argocd.argoproj.io/cleanup`.

Cause : Argo CD traite le hook Helm `pre-delete` comme un hook PreDelete et pose ces finalizers sur l'Application qui le rend. Le rendu `kustomize build --enable-helm` de `main` (`ce6e682f5`) contient ces hooks :

| Application | Job du hook `pre-delete` | Effet attendu du Job |
|---|---|---|
| `infra-security` | `kyverno/kyverno-rm-webhooks`, `kyverno/kyverno-scale-to-zero` | retire les webhooks Kyverno et met ses contrôleurs à zéro |
| `infra-storage` | `longhorn-system/longhorn-uninstall` | désinstalle Longhorn |

- Le réglage Longhorn `deleting-confirmation-flag` vaut `false` au relevé. Ce réglage est la garde de Longhorn contre la désinstallation. Son effet sur ce Job n'est pas testé.
- L'exécution de ces hooks lors d'une suppression sans cascade (`preserveResourcesOnDeletion: true`) n'est pas vérifiée (`NOT_PROVEN`). Traiter la suppression de ces deux Applications comme interdite.
- Préalable à leur migration : retirer les hooks PreDelete du rendu par une PR, puis constater la disparition des finalizers sur le cluster.

### Autres objets Argo

- `homelab` : 79 Applications au total. Les 43 autres (dont 39 `app-*`) : 0 avec finalizer. 5 ApplicationSets et 9 AppProjects : 0 avec finalizer.
- `oracle-a1` : 17 Applications au total. Les 2 autres (dont 1 `app-*`) : 0 avec finalizer. 2 ApplicationSets et 4 AppProjects : 0 avec finalizer.
- ApplicationSets `apps` et `infrastructure` : `preserveResourcesOnDeletion: true` sur les deux clusters.
- Les gabarits `previews` et `previews-guardrails` posent `resources-finalizer.argocd.argoproj.io` sur leurs Applications éphémères. Aucune n'existe au relevé.
- États à régler ou à connaître avant migration (cause non analysée sauf mention) : `app-media-shared` en `Unknown` (`ComparisonError` : le template du Job `media/media-layout-v1` est immuable) ; `infra-root` en `OutOfSync` sur ses 8 Applications `infra-monitoring-*` ; `root` homelab en `Progressing`.

## Finalizers des charges et des volumes

- `homelab` : Deployment, StatefulSet et Cluster : aucun finalizer. PVC : `kubernetes.io/pvc-protection` (92) (protection standard Kubernetes d'un volume utilisé).
- `oracle-a1` : Deployment, StatefulSet et Cluster : aucun finalizer. PVC : `kubernetes.io/pvc-protection` (1) (protection standard Kubernetes d'un volume utilisé).
- `plt105-recovery-20261020/plt105-recovery-pvc` est en suppression depuis le 2026-11-12 22:09 UTC et reste retenu par ce finalizer. Son PV est aussi en suppression. Cause non analysée.

## UID des charges

Comparer ces UID après chaque lot : un UID différent signifie une recréation.

### homelab : Deployment (106)

| Namespace | Nom | UID |
|---|---|---|
| agent-observers | argocd-mcp | `9879a85f-97ee-40b6-a5b2-dfa556214975` |
| agent-observers | grafana-mcp | `5f5348a2-e2b2-4fbb-a77e-aeb0453dd128` |
| agent-sandbox-system | agent-sandbox-controller | `1170d667-27e2-4da2-8be2-4b111885540d` |
| agentgateway | agentgateway | `6ca729b2-06da-431d-bd48-06e5acf93ed8` |
| arc-systems | arc-gha-rs-controller | `d023cf49-968d-4852-950d-4e0ba2b55126` |
| argocd | argocd-applicationset-controller | `bdfdcc2b-3587-4901-819f-fb4558d5b58b` |
| argocd | argocd-dex-server | `836d485c-6793-4785-981d-4dd2e5f180c1` |
| argocd | argocd-notifications-controller | `14d96f77-555f-4c1c-84d0-a2b478acc1d2` |
| argocd | argocd-redis | `60d82022-af67-4fa5-9444-0f1ec1435013` |
| argocd | argocd-repo-server | `3ac72d6e-874c-4a10-a8c6-942a64e215d8` |
| argocd | argocd-server | `7370155c-e431-4319-bc9d-70a19308b740` |
| auth | authentik-server | `e6539d1d-3b10-43d4-a426-c4409914664b` |
| auth | authentik-worker | `2b6e74f1-a5a2-45a5-9122-609a6c2f0088` |
| cert-manager | cert-manager | `5fdc6a90-0392-4c07-9c66-28be0a8faed6` |
| cert-manager | cert-manager-cainjector | `e253be62-557e-47d9-a74d-3ac1f3f93343` |
| cert-manager | cert-manager-webhook | `65ea97b6-0df6-45ed-893c-b114ae71ed6c` |
| cnpg-system | barman-cloud | `42efdcab-de5f-4b0f-9162-7f819205ff46` |
| cnpg-system | cloudnative-pg | `029099f9-8bf6-4d3d-9346-75106e999bf1` |
| csi-proxmox | proxmox-csi-plugin-controller | `e1f1523e-59ce-4272-bdbd-414e7839ab83` |
| dns-exact-resolver | dns-exact-resolver | `9dd5e04d-c95b-4984-84f4-1ea273baa6d6` |
| external-dns-private | external-dns-private | `0c451e24-f925-4358-8db3-d45fc6813620` |
| external-secrets | external-secrets | `0f30bb7f-8cd8-4d61-9284-b79ea3f17efb` |
| external-secrets | external-secrets-cert-controller | `0c5482f7-2585-405d-9bad-0d06138457b5` |
| external-secrets | external-secrets-webhook | `70a0fc9a-46ac-4c98-b5f8-d7d882e8beb2` |
| factory-platform | factory-cube | `f5f9ff17-8f15-4b75-a71a-4bd1b80937d8` |
| factory-platform | factory-cubestore | `4d3d717d-bdb0-4c08-9368-a9748b1f518a` |
| factory-platform | factory-platform | `6f47f1e6-45c2-4aef-ae25-b9b241ef200e` |
| falco | falco-falcosidekick | `dfb2e3d9-c335-4894-a1cf-d2cae7f237d9` |
| fleet | fleet | `949b59dc-56bf-4c40-acd6-629ee4d0121c` |
| fleet | fleet-valkey | `b33d9248-f251-4a68-83be-be46391e23fe` |
| gpt-researcher | gpt-researcher | `82ca940a-a075-43d4-a552-7dfbb2c9e932` |
| gpt-researcher | gptr-nextjs | `657ccc70-2e82-4d12-9709-89f9f0c75ce7` |
| gpt-researcher | ws-rewriter | `fc4ca11e-158a-4341-9941-5e039c54d739` |
| hindsight-personal | hindsight-api | `9d603d4a-3044-48cd-83c8-180d099898ab` |
| immich | immich-machine-learning | `0a7655d1-ee62-4e8c-9451-6ef324dd8d2c` |
| invoice-ninja | invoice-ninja | `18d96f72-d672-44d4-b8db-0cec007921a4` |
| invoice-ninja | invoice-ninja-redis | `ef464564-dcaf-42f8-8458-a8195d563778` |
| it-tools | it-tools | `92909c2b-2734-492c-ae1e-2d28ec7961b8` |
| karakeep | chrome | `334eb61c-9bb1-4267-9b67-4209300f01e9` |
| keda | keda-add-ons-http-controller-manager | `b5fe44ed-8e93-401f-ba96-97114e9477d8` |
| keda | keda-add-ons-http-external-scaler | `15835bff-3e9e-4d05-8259-e9b45ea95023` |
| keda | keda-add-ons-http-interceptor | `d7e432e7-a6c4-4237-a411-7f4cb83e4e09` |
| keda | keda-admission-webhooks | `cb59c497-2b92-4f20-9a6e-3b2c181ffa12` |
| keda | keda-operator | `d8911882-c063-420c-afad-f01118dad5a4` |
| keda | keda-operator-metrics-apiserver | `b8019e85-a1c3-4b37-99c6-bc355edf5c1c` |
| kube-system | cilium-operator | `86ad87f9-586d-42c4-864a-8696dcfcf0c4` |
| kube-system | coredns | `f8523369-f274-46f1-a1bb-168647892061` |
| kube-system | hubble-relay | `ca2f5047-5df5-47b8-9c41-ac2f25ea8c1a` |
| kube-system | hubble-ui | `a00cf261-d022-42de-98fd-812148284b82` |
| kubelet-serving-cert-approver | kubelet-serving-cert-approver | `9427666e-ff9a-4f5d-a3f1-27f87f6f56de` |
| kyverno | kyverno-admission-controller | `3855f10a-b69d-4c29-937d-87118290906a` |
| kyverno | kyverno-background-controller | `97b1c76b-bbb4-4c1e-b422-24ee8fbbf1ba` |
| kyverno | kyverno-cleanup-controller | `6eef515c-2a02-46e9-837e-8fa6e3b78886` |
| kyverno | kyverno-reports-controller | `a717dffc-dfa7-4528-8099-ce325f3a2741` |
| librechat | librechat-librechat | `6616bd47-1ce1-430c-beda-89437599ed64` |
| librechat | librechat-mongodb | `43bdccb7-ed3d-421d-9e47-ca5425156b02` |
| longhorn-system | csi-attacher | `cf711fa4-64f4-4f06-ade7-09b8b77cd7a7` |
| longhorn-system | csi-provisioner | `407a2600-7736-4830-a031-abc06dd26cbc` |
| longhorn-system | csi-resizer | `ddcda6b8-3b29-44af-9f0b-bf295216a194` |
| longhorn-system | csi-snapshotter | `c9735577-2328-47ce-bf95-a0ceb95a5ffb` |
| longhorn-system | longhorn-driver-deployer | `a573f6f0-81a0-4a27-bb7c-89cec83803bf` |
| longhorn-system | longhorn-ui | `66143d1e-5887-4f46-bf06-e0ed704c6cf1` |
| mastra-factory | mastra-factory | `7c7cec5a-2718-4997-9cfd-522e07d4f87a` |
| matrix | matrix-element-web | `7b02e392-9a25-43a3-8419-1c76d5ed1f95` |
| matrix | matrix-haproxy | `a711fde6-a8c6-40f4-b73b-a4261045575f` |
| matrix | matrix-matrix-authentication-service | `73edff35-4b9a-4576-9dd4-3053cbdeb543` |
| mealie | mealie | `77281b36-cf03-42a3-b395-12e53be8ec2a` |
| media | aiostreams | `dd006721-0aef-4187-9342-2d0020718466` |
| media | bookorbit | `39501554-c80e-4923-90ce-282a87eda555` |
| media | polyfin | `1407ad8d-8cb5-403f-8538-2371c31cea6a` |
| media | qbittorrent-mam | `3d52cbc4-b31a-4c46-9b38-920984460d3c` |
| metrics-server | metrics-server | `a640c8cb-7a8e-4af3-8071-5dd0c17b6f6e` |
| monitoring | alloy | `3ef5881b-2cf9-4b1e-b76f-c7bfc07540c3` |
| monitoring | blackbox-exporter | `78aa8794-5bb9-438b-8779-ecd7221a4957` |
| monitoring | kube-prometheus-stack-grafana | `a34ea155-d328-4d4e-97b7-7d0a75a65394` |
| monitoring | kube-prometheus-stack-kube-state-metrics | `4de790f0-675d-410a-a91e-0bb0c3432d39` |
| monitoring | kube-prometheus-stack-operator | `ece5dddc-fc4b-477c-aa75-ccfd1bd7fad0` |
| monitoring | loki-gateway | `f11284f4-f799-4d0c-8f40-87d51b070dae` |
| monitoring | tempo | `29bb91e4-806f-415c-9062-60b56593d8c2` |
| music-assistant | music-assistant | `ad408ae2-81b2-41bd-87fb-554ec4b1415b` |
| ntfy | ntfy | `ad156c64-fac6-4639-8dd0-6bce5f87bc91` |
| open-connector | open-connector | `bda21496-98c3-4cd6-9173-4b27f2c8c852` |
| opencode | opencode-web | `a222f778-8eb5-4b0e-8b6b-833767ef140b` |
| optio | optio-api | `0ac1a843-0d18-4f77-833b-94ee0b93cfba` |
| optio | optio-redis | `6a492c1b-f700-4191-8399-29b05be1a3b5` |
| paperless | paperless | `bea7470b-3f52-4082-975e-045670e01978` |
| paperless | paperless-redis | `b767cf10-5e0c-4913-93f3-91ea8f3c5097` |
| pinepods | pinepods | `031f24a1-d10d-4d6c-812c-6f9174e67191` |
| pinepods | pinepods-valkey | `4dd09d10-a388-471f-8d20-6bad6bb09245` |
| reloader | reloader-reloader | `fa52c159-4492-4b10-a12c-6ee63adf5ff2` |
| romm | romm | `360837d9-e32d-42ed-9ba2-da658e0c06e8` |
| rustical-pilot | rustical | `0081e5e9-0f01-4721-b818-d05e26e575c5` |
| searxng | searxng | `9593c45c-b42a-4b20-8070-e52cf0519b1e` |
| stirling-pdf | stirling-pdf | `5e094462-daa7-47c0-99a9-2623a5a28910` |
| sure | sure-redis | `bb231d7f-b088-4250-9a01-92dc8ed5b671` |
| sure | sure-web | `c3237251-f036-4551-a1e3-2fe1e7aaa139` |
| sure | sure-worker | `3506e6ad-2574-40e0-bccf-b38e6da3a998` |
| svc-idp-e2e | idp-e2e | `01d437b5-5dd8-49bf-aa15-7259516dca47` |
| trilium | trilium | `998366e0-aeea-443c-913e-3f9a911c91c8` |
| trivy-system | trivy-operator | `50568075-526d-45b9-ae14-a4cbb2a379ed` |
| velero | velero | `892cb89f-f334-474f-bd29-d9619152e8ba` |
| vertical-pod-autoscaler | vpa-vertical-pod-autoscaler-recommender | `bcb366f6-c0f3-414f-85c3-608e810a7f54` |
| vikunja | vikunja | `1487799c-b90a-47c8-8ef8-e2bf41da3651` |
| wellness | sparkyfitness-frontend | `c406359e-0f3f-4385-876e-f742b41f8c13` |
| wellness | sparkyfitness-garmin | `53c03336-2858-4503-b388-f37fdcf4caae` |
| wellness | sparkyfitness-server | `b31f0a7b-bfd1-4c53-92a5-bd2817c9e203` |

### homelab : StatefulSet (18)

| Namespace | Nom | UID |
|---|---|---|
| argocd | argocd-application-controller | `a38470ac-1981-4a40-bb90-e1c365ea122b` |
| fleet | fleet-mysql-fast | `5e0c6db3-5884-4b2d-91bc-8ce9647fc632` |
| home-assistant | home-assistant | `6b904e18-3e43-49d4-8227-4f672e544e68` |
| immich | immich-redis-master | `7180042c-34f9-4bfb-a52f-0663b801f75d` |
| immich | immich-server | `d6fcbc05-aeaf-482d-8d3c-40ccbcfc70e0` |
| invoice-ninja | invoice-ninja-mysql | `e59de39c-4c4f-427d-bcc8-24850027521f` |
| karakeep | meilisearch | `a26b1d82-8ba2-4a0e-8a12-98286d340be7` |
| karakeep | web | `b4708965-d5a6-41ef-8bc1-4c7d80360ee9` |
| matrix | matrix-synapse-main | `942e2091-a4ce-4182-ab36-a12525081338` |
| monitoring | alertmanager-kube-prometheus-stack-alertmanager | `2c41cf26-27a8-4547-bf74-d581b7f76f4a` |
| monitoring | loki | `475d6723-0e9e-46a3-bf2f-931815ae55e5` |
| monitoring | prometheus-kube-prometheus-stack-prometheus | `894ac0ae-500e-4a5d-bc2e-b71070bd5186` |
| mqtt | mosquitto | `b1513145-41f2-4834-93fc-bfd51eb576ef` |
| optio | optio-repo-1c26f288001d1a0a32605b62 | `d2a59577-2de8-4056-9026-a8861cdc7e8c` |
| optio | optio-repo-3cd90f6d4dc15d217e4f00c0 | `56a4ec35-909a-4378-91f8-edce08674162` |
| optio | optio-repo-b3c34f2808185f738aae7989 | `4a03c9fe-be4f-40c8-88a3-75cbb0c3a6c4` |
| optio | optio-repo-f6a5b151b4e0f3499cde828f | `318f8d45-bc5a-4509-87c9-07f5dd4b2926` |
| trivy-system | trivy-server | `5c3f09c6-5108-44ca-8e82-5a09095b0657` |

### homelab : Cluster CNPG (21)

| Namespace | Nom | UID | Phase | Dernier Backup terminé (UTC) |
|---|---|---|---|---|
| auth | authentik-postgresql-restored | `f3f07f56-e294-4403-b378-a62eca54923b` | Cluster in healthy state | 2026-11-29 02:05 |
| databases | pg-shared-homelab | `b7d32389-ab1c-4dcd-92bc-7dc8cfc5cbe3` | Cluster in healthy state | 2026-11-29 03:41 |
| factory-platform | factory-platform-pg2 | `e2a7f25a-86ed-4878-ae74-4e654edcfd28` | Cluster in healthy state | 2026-11-11 17:32 |
| factory-platform | factory-platform-postgresql | `668aa52f-4d13-4b5e-bab2-19fd86883995` | Cluster cannot proceed to reconciliation due to an error while interacting with plugins | - |
| factory-platform-recovery | factory-platform-restore-20261104 | `0fb90335-05d0-4d6c-9937-a7331081c882` | Cluster in healthy state | - |
| hindsight-personal | hindsight-db | `11510731-fb20-4d8e-a753-3562d57e332e` | Cluster in healthy state | 2026-11-29 03:35 |
| hindsight-restore-drill | hindsight-db-drill | `540391fc-9cb1-4e5e-9df2-5f1ced5e0a62` | Cluster in healthy state | - |
| immich | immich-postgresql | `9652604d-5922-4742-abcd-5eb9c4acde56` | Cluster in healthy state | 2026-11-29 03:05 |
| mastra-factory | mastra-factory-postgresql | `d14cf70f-ef97-4eed-bb1e-8ca1a8bd29ac` | Cluster in healthy state | 2026-11-29 03:39 |
| matrix | matrix-mas-postgresql-fast | `3488287d-5865-4ed4-a9bf-f5c08007fa50` | Cluster in healthy state | 2026-11-29 04:00 |
| matrix | matrix-synapse-postgresql-fast | `d7a5684c-8dd9-4e8c-8a83-821af4085df4` | Cluster in healthy state | 2026-11-29 03:30 |
| media | bookorbit-postgresql | `3c77a2a9-e594-4d1e-bd05-fba02373295f` | Cluster in healthy state | 2026-11-29 07:05 |
| media | polyfin-db | `dcfd4a11-1569-4964-823a-ed8083d08199` | Cluster in healthy state | 2026-11-29 06:41 |
| paperless | paperless-postgresql | `c8cfb686-2532-4a16-b069-4d3e26bc53e0` | Cluster in healthy state | 2026-11-29 06:35 |
| pg-shared-oke-drill | pg-shared-offsite | `bdcbbd73-1689-45d6-a3b3-c09546d20343` | Cluster in healthy state | - |
| pg-shared-restore-drill | pg-shared-restore | `b142cadd-fbc5-441c-99db-fb4f5fab1264` | Cluster in healthy state | - |
| pinepods | pinepods-db | `c22e207e-835d-457f-b8a7-3178fbb5921b` | Cluster in healthy state | 2026-11-29 03:36 |
| romm | romm-postgresql | `550e1b57-a740-48a8-a414-82376c37c186` | Cluster in healthy state | 2026-11-29 03:39 |
| sure | sure-postgresql | `c3ba9da8-c7d5-4944-b94a-3c797a3eb3ce` | Cluster in healthy state | 2026-11-29 06:35 |
| vikunja | vikunja-postgresql | `6d86e4ab-6914-4b0b-857d-7f8b817898ba` | Cluster in healthy state | 2026-11-29 06:40 |
| wellness | sparkyfitness-db | `3a2ea213-fd2a-4908-abc1-ce8e61baab93` | Cluster in healthy state | 2026-11-29 07:05 |

### oracle-a1 : Deployment (21)

| Namespace | Nom | UID |
|---|---|---|
| arc-systems | arc-gha-rs-controller | `3241e417-13b2-4c42-ad18-309d55b16e6d` |
| argocd | argocd-applicationset-controller | `26517dad-c90a-4fd2-9969-a6b301db2ad1` |
| argocd | argocd-redis | `d9369976-8a1a-40ea-b854-5eaaec43bd62` |
| argocd | argocd-repo-server | `6c4cf797-cfbe-4e6f-9301-e57026d4de99` |
| argocd | argocd-server | `bb00aea8-d21a-463b-b394-49e6f1aea396` |
| cert-manager | cert-manager | `1908660c-b06f-496e-812d-0cbe1e9c74c1` |
| cert-manager | cert-manager-cainjector | `13e96a96-bbf8-44c6-9cc2-3102affc707d` |
| cert-manager | cert-manager-webhook | `741adb58-93e0-45ea-9a21-b06c334b895f` |
| cloudflared | cloudflared | `a26f9b5d-e084-4b41-9dcc-e57e56d03429` |
| cnpg-system | barman-cloud | `674f316a-27f9-4ca4-ac2e-78eb7e4fd8c0` |
| cnpg-system | cloudnative-pg | `2146578a-c1d5-443e-b161-6d7ed2a21b89` |
| external-secrets | external-secrets | `339ccd32-8521-4640-a746-34903bdd5689` |
| external-secrets | external-secrets-cert-controller | `d3d85850-7485-4bf6-a09d-aa223328367a` |
| external-secrets | external-secrets-webhook | `64400128-d8a3-4dbf-84aa-23a4c17ca16e` |
| kube-system | cilium-operator | `2813cc4a-1a45-48a2-b280-3ea47d86992e` |
| kube-system | coredns | `53e181b3-488c-45b1-9479-279088d35064` |
| kube-system | kube-dns-autoscaler | `df352816-0c92-45f8-a5d6-c7732f1d424e` |
| monitoring | alloy | `4bebcef1-6b38-464d-8edf-5c58a879a8e0` |
| monitoring | kube-state-metrics | `c6adf9e8-7daa-4fbe-ab67-66f56a20b960` |
| netbird | netbird-router | `d3ee3d0e-48a9-45e1-a1ad-522c76bec280` |
| whoami | whoami | `5d0853e1-ebcf-47c5-8eab-c705f0f2e8b0` |

### oracle-a1 : StatefulSet (1)

| Namespace | Nom | UID |
|---|---|---|
| argocd | argocd-application-controller | `a5be2034-489e-4ca9-9992-f23c7e694ba1` |

### oracle-a1 : Cluster CNPG (1)

| Namespace | Nom | UID | Phase | Dernier Backup terminé (UTC) |
|---|---|---|---|---|
| databases | pg-shared | `0074273d-0781-44e7-877a-5b775cb475b1` | Cluster in healthy state | 2026-11-29 03:50 |

## PVC : UID et dernière sauvegarde

Dates en UTC. `-` : aucune sauvegarde terminée trouvée dans les objets présents au relevé.

- Velero : dernier `PodVolumeBackup` `Completed` portant l'UID du PVC (copie Kopia du système de fichiers).
- Longhorn : dernier `Backup` Longhorn `Completed` du volume. Le contrat du dépôt ne compte pas Longhorn comme sauvegarde applicative.
- CNPG : dernier `Backup` `completed` du Cluster actuel (même UID). L'archivage WAL n'est pas daté ici.

### homelab (92)

| Namespace | PVC | UID | Velero | Longhorn | CNPG |
|---|---|---|---|---|---|
| agentgateway | agentgateway-state | `00d1af5f-70e1-4dcf-81db-6e4e1f12255f` | 2026-11-29 05:10 | 2026-11-29 03:17 | - |
| auth | authentik-postgresql-restored-1 | `277463dc-3f40-424e-b719-b61f4c9c75d7` | - | 2026-11-29 03:21 | 2026-11-29 02:05 |
| auth | authentik-postgresql-restored-1-wal | `c6bded68-eacf-4776-9cd7-eb7dbfd1be07` | - | 2026-11-29 03:38 | 2026-11-29 02:05 |
| databases | pg-shared-homelab-1 | `920329c6-5d57-427c-b505-78149aab059b` | - | 2026-11-29 03:41 | 2026-11-29 03:41 |
| databases | pg-shared-homelab-1-wal | `7d2b3939-241c-48da-abd5-f010a780138b` | - | 2026-11-29 03:35 | 2026-11-29 03:41 |
| factory-platform | factory-cubestore-data | `610b4549-755e-4cc4-bfd7-f6992bd5252d` | 2026-11-29 05:20 | 2026-11-29 03:25 | - |
| factory-platform | factory-platform-pg2-1 | `6fcd7937-250b-40f8-9ccd-a664117b0fa1` | 2026-11-29 05:21 | 2026-11-29 03:31 | 2026-11-11 17:32 |
| factory-platform | factory-platform-pg2-1-wal | `c1ae2345-807a-453e-aa43-d02080ef35f2` | 2026-11-29 05:22 | 2026-11-29 03:50 | 2026-11-11 17:32 |
| factory-platform | factory-platform-postgresql-1 | `4d36ef0a-f61a-48a0-b4c8-b7505dd68544` | 2026-11-29 05:22 | 2026-11-29 03:25 | - |
| factory-platform | factory-platform-postgresql-1-wal | `6c7fc713-8f13-4f2c-9ede-d17ba810da12` | 2026-11-29 05:23 | 2026-11-29 03:31 | - |
| factory-platform-recovery | factory-platform-restore-20261104-1 | `c6eb6bd3-c62c-405a-a17f-a4169f8dc068` | - | 2026-11-29 03:37 | - |
| factory-platform-recovery | factory-platform-restore-20261104-1-wal | `a1cdc2e0-03db-42b8-b247-0f984d97bb16` | - | 2026-11-29 03:48 | - |
| fleet | data-fleet-mysql-0 | `c1086f5a-88af-4b1d-99ad-c399a9eabf2a` | - | 2026-11-15 03:40 | - |
| fleet | data-fleet-mysql-fast-0 | `3cfa6ffa-b6f0-4c40-acfe-3a4a81354fd0` | 2026-11-29 02:36 | 2026-11-29 03:24 | - |
| gpt-researcher | gpt-researcher-logs | `da660141-8950-43dd-9879-df97b5fb4d69` | - | 2026-11-29 03:27 | - |
| gpt-researcher | gpt-researcher-my-docs | `e98d4982-6a96-43f5-b113-9ae60b7bb591` | 2026-11-29 02:06 | 2026-11-29 03:36 | - |
| gpt-researcher | gpt-researcher-outputs | `a8ed511c-b30e-41b7-87a7-a9fe9c3a8ff1` | 2026-11-29 02:06 | 2026-11-29 03:36 | - |
| hindsight-personal | hindsight-db-1 | `39f97cb9-254d-4290-b19b-3324f6b59f6f` | - | 2026-11-29 03:23 | 2026-11-29 03:35 |
| hindsight-personal | hindsight-db-1-wal | `63b61825-60a2-4551-b215-84e6420d4f6b` | - | 2026-11-29 03:29 | 2026-11-29 03:35 |
| hindsight-restore-drill | hindsight-db-drill-1 | `10b3ca36-1d6d-4084-bc61-6dc238289547` | - | 2026-11-29 03:18 | - |
| home-assistant | home-assistant-home-assistant-0 | `1b4227d4-8b89-4e5e-9a0a-e52f95125314` | 2026-11-29 02:31 | 2026-11-29 03:22 | - |
| immich | immich-postgresql-1 | `f5a1f474-7ea3-437d-b2ca-057876a5faa9` | - | 2026-11-29 03:39 | 2026-11-29 03:05 |
| immich | immich-postgresql-1-wal | `fc22d086-ef1e-4859-bce3-d52a96422720` | - | 2026-11-29 03:47 | 2026-11-29 03:05 |
| immich | library-immich-server-0 | `194b13bc-0fd2-4188-8149-0bd94a933a68` | 2026-11-29 02:02 | 2026-11-29 03:19 | - |
| immich | redis-data-immich-redis-master-0 | `a09c12b9-203b-4610-8558-1e6f8088c18c` | - | 2026-11-29 03:47 | - |
| invoice-ninja | data-invoice-ninja-mysql-0 | `4bdf3387-12d8-4411-a983-e04b8bb60330` | 2026-11-29 04:36 | 2026-11-29 03:23 | - |
| invoice-ninja | invoice-ninja-public | `54a4e806-9751-4173-b6c7-ca2ee524e20c` | 2026-11-29 04:35 | 2026-11-29 03:26 | - |
| invoice-ninja | invoice-ninja-redis | `0b34e6f1-bb60-402f-a3de-6ecc9b715eda` | 2026-11-29 04:36 | 2026-11-29 03:17 | - |
| invoice-ninja | invoice-ninja-storage | `89af7f14-5558-4585-a0da-07dfaecd4b8c` | 2026-11-29 04:35 | 2026-11-29 03:40 | - |
| karakeep | data-web-0 | `3be51ab3-1ad1-4293-94f4-68989a263941` | 2026-11-29 02:03 | 2026-11-29 03:23 | - |
| karakeep | meilisearch-data-meilisearch-0 | `ea952b64-42d9-42ac-b65d-585f2474e0f9` | - | 2026-11-29 03:49 | - |
| librechat | librechat-librechat-images | `66634434-01b3-4c9a-a659-7aad4f32b440` | 2026-11-29 05:50 | 2026-11-29 03:30 | - |
| librechat | librechat-mongodb | `0b1a9d5b-e986-43f9-987b-d503310ba25e` | 2026-11-29 05:51 | 2026-11-29 03:20 | - |
| mastra-factory | mastra-factory-postgresql-1 | `c208fd24-8ccd-46ed-be99-caa3976dc849` | - | 2026-11-29 03:37 | 2026-11-29 03:39 |
| mastra-factory | mastra-factory-postgresql-1-wal | `cd18e0bb-d14d-4f32-8a06-5ed7228a7937` | - | 2026-11-29 03:45 | 2026-11-29 03:39 |
| matrix | matrix-mas-postgresql-fast-1 | `19e6f025-4058-440b-bf48-cfc8e81ba7a5` | 2026-11-29 02:45 | 2026-11-29 03:20 | 2026-11-29 04:00 |
| matrix | matrix-mas-postgresql-fast-1-wal | `9b065152-c981-4197-9b6a-3dc91a2ba79b` | 2026-11-29 02:46 | 2026-11-29 03:40 | 2026-11-29 04:00 |
| matrix | matrix-synapse-media-fast | `aabacfbd-67bb-48ea-a8e6-7b18a57c30ab` | 2026-11-29 02:47 | 2026-11-29 03:17 | - |
| matrix | matrix-synapse-postgresql-fast-1 | `1c150f19-544c-4f5e-94d4-7fafdba90ea9` | 2026-11-29 02:48 | 2026-11-29 03:22 | 2026-11-29 03:30 |
| matrix | matrix-synapse-postgresql-fast-1-wal | `06798015-b2b8-4da8-ac0a-1f1510f306a0` | 2026-11-29 02:48 | 2026-11-29 03:18 | 2026-11-29 03:30 |
| mealie | mealie-data | `9856cd02-05f4-4a3b-b299-78da26932861` | 2026-11-27 04:10 | 2026-11-27 03:31 | - |
| media | aiostreams-data | `fca592e3-de5c-4843-ac8f-b8a914cd4b93` | 2026-11-29 05:15 | 2026-11-29 03:50 | - |
| media | bookorbit-data | `57a218ec-9414-4c54-bb76-83c3f5074a84` | 2026-11-29 02:01 | 2026-11-29 03:26 | - |
| media | bookorbit-postgresql-1 | `719cc150-bf44-4ca6-b103-6499c5004f51` | - | 2026-11-29 03:32 | 2026-11-29 07:05 |
| media | media-share | `b6475b57-666c-45cf-8b63-1cca1568c8a1` | 2026-11-05 09:11 | - | - |
| media | polyfin-data | `249710b5-f160-448f-902a-42dde3617c41` | - | 2026-11-29 03:18 | - |
| media | polyfin-db-1 | `dea153ab-9614-43fd-924a-caf39569ab7b` | - | 2026-11-29 03:28 | 2026-11-29 06:41 |
| media | prowlarr-config | `ed370998-3ac5-4b2a-87bb-eda69ae770a7` | 2026-11-21 12:23 | 2026-11-20 03:54 | - |
| media | qbittorrent-mam-config | `f22688ac-72d3-4dbe-b7bc-5a102e2c7eee` | 2026-11-29 02:00 | 2026-11-29 03:50 | - |
| monitoring | prometheus-kube-prometheus-stack-prometheus-db-prometheus-kube-prometheus-stack-prometheus-0 | `9f266b42-c332-48bd-8704-25e88fdf82eb` | 2026-11-05 01:38 | 2026-11-29 03:45 | - |
| monitoring | storage-loki-0 | `d27f9f77-ba98-4db3-bea3-d141a6d3a5cc` | 2026-11-05 01:33 | 2026-11-29 03:47 | - |
| mqtt | data-mosquitto-0 | `b561da7d-c8a6-40b1-a174-4952b89a87ab` | 2026-11-29 02:04 | 2026-11-29 03:48 | - |
| music-assistant | music-assistant-data | `5b05d6b7-9753-426d-bd6d-8e463d84a4cc` | 2026-11-29 02:01 | 2026-11-29 03:25 | - |
| ntfy | ntfy-data | `e754787a-b9fb-46e4-ac37-f97670c96181` | 2026-11-29 04:25 | 2026-11-29 03:27 | - |
| open-connector | open-connector-data | `5e7795aa-ed40-44cf-bb97-192fe544acf4` | 2026-11-29 04:52 | 2026-11-29 03:36 | - |
| opencode | opencode-data-pvc | `9f6b5ebb-f971-486d-8e14-b0a439becea5` | 2026-11-29 02:02 | 2026-11-29 03:45 | - |
| opencode | opencode-workspace-pvc | `a28d331b-42b3-43a7-9d0d-228950996675` | 2026-11-29 02:02 | 2026-11-29 03:48 | - |
| optio | home-optio-repo-1c26f288001d1a0a32605b62-0 | `fd82e3ff-6dc2-4c4b-b463-f2a0ca85bded` | - | - | - |
| optio | home-optio-repo-3cd90f6d4dc15d217e4f00c0-0 | `c1a69c4a-989b-4fba-8229-82ee674d5065` | - | - | - |
| optio | home-optio-repo-b3c34f2808185f738aae7989-0 | `5b7adefc-d094-42e9-93b7-115888dc7135` | - | - | - |
| optio | home-optio-repo-f6a5b151b4e0f3499cde828f-0 | `6997ba12-df69-4039-a810-478c25122a2f` | - | 2026-11-29 03:30 | - |
| optio | workspace-optio-repo-1c26f288001d1a0a32605b62-0 | `e3965c30-fa33-4532-af87-0c94e834b11a` | - | - | - |
| optio | workspace-optio-repo-3cd90f6d4dc15d217e4f00c0-0 | `b698cc13-ac21-46da-8f72-4cde079357c7` | - | - | - |
| optio | workspace-optio-repo-b3c34f2808185f738aae7989-0 | `c536c718-6610-46cb-a591-36e56f5f71f9` | - | - | - |
| optio | workspace-optio-repo-f6a5b151b4e0f3499cde828f-0 | `a0ec8424-b96c-4569-8ea5-ddc56846e8b0` | - | 2026-11-29 03:42 | - |
| paperless | paperless-data | `de267e13-a4da-45f8-8eab-c98261d42c06` | 2026-11-29 04:40 | 2026-11-29 03:27 | - |
| paperless | paperless-media | `bc912139-827d-4859-81da-62b34df85b88` | 2026-11-29 04:40 | 2026-11-29 03:49 | - |
| paperless | paperless-postgresql-1 | `dfd8b35a-0e47-47c0-bef7-3d2728c6af04` | - | 2026-11-29 03:29 | 2026-11-29 06:35 |
| pg-shared-oke-drill | pg-shared-offsite-1 | `85859726-aca8-4984-b0bf-500889e464b2` | - | 2026-11-29 03:29 | - |
| pg-shared-restore-drill | pg-shared-restore-1 | `b4bbbbae-b86a-4a25-b476-e19dfd8db13c` | - | - | - |
| pinepods | pinepods-backups | `8fc0d39e-ffe2-4d48-bd88-033dc24eaaa8` | - | 2026-11-29 03:40 | - |
| pinepods | pinepods-db-1 | `6033a03d-6929-4232-86f2-a6fc0693d204` | - | 2026-11-29 03:48 | 2026-11-29 03:36 |
| pinepods | pinepods-downloads | `204b4ffb-157c-4df0-9e55-4f3c98dcb637` | - | 2026-11-29 03:22 | - |
| plt105-recovery-20261020 | plt105-recovery-pvc | `95e7eaa9-c966-4825-8977-18ca826351c1` | - | - | - |
| romm | romm-assets | `5f6b2466-92a7-4d23-a82c-405b4bbc0893` | 2026-11-29 02:25 | 2026-11-29 03:36 | - |
| romm | romm-library | `5d4fa874-1d25-4dfc-b8e2-66b573e52044` | 2026-11-29 02:25 | 2026-11-29 03:51 | - |
| romm | romm-postgresql-1 | `d8c8fa36-7808-43aa-978a-15f77ce6058d` | - | 2026-11-29 03:50 | 2026-11-29 03:39 |
| romm | romm-postgresql-1-wal | `08fff3ea-806d-4200-8603-b6149b53c763` | - | 2026-11-29 03:17 | 2026-11-29 03:39 |
| romm | romm-redis-data | `9a2eff37-10b8-4653-8afe-153d8363b666` | 2026-11-29 02:25 | 2026-11-29 03:41 | - |
| romm | romm-resources | `481ce04c-d637-46ba-bfcb-326bb3085243` | 2026-11-29 02:26 | 2026-11-29 03:24 | - |
| rustical-pilot | rustical-data | `3eec1c3c-8a5b-43ca-8f43-f0dedd2c65ff` | - | - | - |
| rustical-pilot | rustical-data-bulk | `6a53197c-403b-480f-a063-4c2aa60ee990` | 2026-11-29 02:15 | 2026-11-29 03:31 | - |
| stirling-pdf | stirling-config | `98dd4209-2bd4-450e-8a51-f2973d985edc` | 2026-11-27 05:10 | 2026-11-27 03:32 | - |
| sure | sure-postgresql-1 | `b567dc2f-1b45-49d4-9227-62d1a9e7f4c7` | - | 2026-11-29 03:37 | 2026-11-29 06:35 |
| sure | sure-storage | `5a05363b-37f7-47ab-b7a1-1fbdb17a1a87` | 2026-11-29 04:15 | 2026-11-29 03:26 | - |
| trilium | trilium-data | `787954ec-4a93-497e-a3e9-08eedb883ced` | 2026-11-27 02:02 | 2026-11-27 03:46 | - |
| trivy-system | data-trivy-server-0 | `799bbd6f-3939-4403-9b40-2974d89ada20` | - | 2026-11-29 03:35 | - |
| vikunja | vikunja-files | `71b755ed-d19a-4434-962c-f7c704fed7c8` | 2026-11-29 05:40 | 2026-11-29 03:32 | - |
| vikunja | vikunja-postgresql-1 | `34196fb6-fcd7-4d83-a96d-eb90c6f40be4` | - | 2026-11-29 03:23 | 2026-11-29 06:40 |
| wellness | sparkyfitness-db-1 | `4f9c18e2-5def-401d-a629-18aae3626f60` | - | 2026-11-29 03:26 | 2026-11-29 07:05 |
| wellness | sparkyfitness-server-backup | `1705fb18-f539-4398-9368-c789b0b747af` | 2026-11-29 04:51 | 2026-11-29 03:20 | - |
| wellness | sparkyfitness-server-uploads | `a2f55919-4408-4066-915e-2a45ff4eb58b` | 2026-11-29 04:51 | 2026-11-29 03:51 | - |

### oracle-a1 (1)

| Namespace | PVC | UID | CNPG |
|---|---|---|---|
| databases | pg-shared-1 | `89eb3e35-692a-44b0-a3ba-8cf3bea022e2` | 2026-11-29 03:50 |

`oracle-a1` n'a ni Velero ni Longhorn (CRD absentes).

### homelab : PV sans PVC (`Released`)

| PV | Ancien PVC | Velero | Longhorn |
|---|---|---|---|
| `pvc-05107293-50b6-4103-a658-e27e58526b28` | pg-shared-restore-drill/pg-shared-restore-1 | - | - |
| `pvc-0a1c709c-aef4-4a51-b554-a33b1744db88` | hindsight-restore-20261110/hindsight-db-restore-1 | - | 2026-11-16 03:28 |
| `pvc-109fd9a6-83c7-4410-9656-af890410d4dc` | drill-paperless/paperless-media | - | - |
| `pvc-2a6214e2-92b6-4ea8-bd15-d3e6764748e2` | pg-shared-restore-drill/pg-shared-restore-1 | - | - |
| `pvc-2c40f0a6-9832-457e-89b9-82c88a546c7c` | drill-paperless/paperless-postgresql-1 | - | - |
| `pvc-3f3c6d2f-dbed-4057-85cc-9d2a66e4e4ee` | drill-paperless/paperless-data | - | - |
| `pvc-4f912925-ec0c-4d95-a374-b9111607c6ae` | hindsight-restore-20261110/hindsight-db-restore-1-wal | - | 2026-11-16 03:56 |
| `pvc-8affd5e3-cb1c-4c4e-9df8-52941f4f6e14` | pg-shared-restore-drill/pg-shared-restore-1 | - | - |
| `pvc-9b107dd4-1c73-442e-8282-59d130b28696` | hindsight-oke-drill/hindsight-db-offsite-1 | - | - |
| `pvc-b780c23a-4c8d-4772-bb62-5e489b22657e` | drill-ntfy2/ntfy-data | - | - |
| `pvc-c1109f3c-9ebf-485a-b810-1653b6b39f2c` | drill-ntfy/ntfy-data | - | - |

## Écarts de sauvegarde

Les 15 `ScheduledBackup` CNPG de homelab ont un dernier déclenchement le 29/11. Voir les tableaux des Clusters pour la date du dernier `Backup` terminé.

| Volumes (homelab) | Constat |
|---|---|
| `mealie/mealie-data`, `trilium/trilium-data`, `stirling-pdf/stirling-config` | dernières copies Velero et Longhorn le 27/11. Au relevé, les volumes sont détachés et les Deployments sont à 0 réplica. La planification Velero du namespace a tourné le 29/11 sans copier le volume. Lien avec la mise à zéro : probable, non prouvé |
| `media/prowlarr-config` | Velero 21/11, Longhorn 20/11 ; volume détaché |
| `monitoring/storage-loki-0`, volume Prometheus | Velero 05/11 seulement ; aucune planification Velero pour `monitoring` ; copie Longhorn le 29/11 |
| `fleet/data-fleet-mysql-0` | aucune copie Velero ; Longhorn 15/11 ; volume détaché (le Pod actif utilise `data-fleet-mysql-fast-0`) |
| `media/media-share` | exclu de Velero (label) et de Longhorn (groupe `media-no-backup`) ; une copie Velero ancienne (05/11) |
| `rustical-pilot/rustical-data` | aucune copie ; volume détaché (le Pod actif utilise `rustical-data-bulk`) |
| `factory-platform/factory-platform-pg2-*` | dernier `Backup` CNPG le 11/11 (`ObjectStore` : dernier succès le 15/11), sans plugin de sauvegarde sur le Cluster ; Velero et Longhorn le 29/11 |
| `factory-platform/factory-platform-postgresql-*` | aucun `Backup` CNPG présent ; Cluster en erreur de plugin ; Velero et Longhorn le 29/11 |
| Clusters de restauration et de drill (`factory-platform-recovery`, `hindsight-restore-drill`, `pg-shared-oke-drill`, `pg-shared-restore-drill`) | aucun `Backup` CNPG ; `pg-shared-restore-drill` sans aucune copie |
| PVC `optio` (`longhorn-bulk-scratch`) | 6 sur 8 sans copie ; classe jetable par son nom, politique non vérifiée |
| `plt105-recovery-20261020/plt105-recovery-pvc` | aucune copie ; volume de récupération en suppression |
| `media/polyfin-data`, `immich/redis-data-immich-redis-master-0`, `karakeep/meilisearch-data-meilisearch-0`, `trivy-system/data-trivy-server-0` | aucune copie Velero ; copie Longhorn le 29/11 seulement |
| `gpt-researcher/gpt-researcher-logs`, `pinepods/pinepods-backups`, `pinepods/pinepods-downloads` | exclus de Velero (label) ; copie Longhorn le 29/11 |
| PVC CNPG hors `matrix` et `factory-platform` | pas de copie Velero ; la sauvegarde applicative est CNPG |

## Limites

- Une sauvegarde terminée ne prouve pas une restauration. Aucune restauration n'a été faite pour ce relevé.
- Le contenu des dépôts de sauvegarde (R2) n'a pas été lu. Les dates viennent des objets Kubernetes.
- Les objets de sauvegarde expirés ne sont plus visibles.
- Les UID des objets hors Deployment, StatefulSet, PVC et Cluster CNPG ne sont pas relevés.
