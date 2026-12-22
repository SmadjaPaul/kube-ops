# Add or retire a Kubernetes service — agent recipe

Authority: [AGENTS.md](../../AGENTS.md). Keep upstream Kubernetes/Helm/Kustomize and Git → Argo CD; **do not** create a second service DSL or a provisioning controller.

## Start with evidence

1. Run `mise run inventory`: Git-only Argo ApplicationSet roots and local Kustomize imports, **not** pod/runtime status. Inactive directories must never count toward node CPU requests.
2. An app is declared by `k8s/applications/<domain>/<app>/argocd-app.yaml`: ApplicationSet `apps` creates Application `app-<name>` from it (contract: `docs/operations/argo-app-descriptor.md`). Never edit an ApplicationSet to add an app. Infrastructure roots stay listed in `k8s/bootstrap/argocd-root/infrastructure-applicationset.yaml`; the `media` domain is still one Application `apps-media`.
3. Follow the golden path `.agents/skills/deploy-a-service/SKILL.md` (decision tree Q0-Q7), then copy the smallest *active* reference:
   - Stateless LAN service: `k8s/applications/tools/it-tools` (omit its KEDA-specific pieces unless justified).
   - Regular user app with OIDC and a PVC: `k8s/applications/catalog/mealie`.
   - Business Gateway and restore: `k8s/applications/business/invoice-ninja` (retired 2026-12-08, PLT-737: restore files only, not a live example).
   - Do **not** use paperless or RomM as references: they carry dedicated CNPG `Cluster`s classed "to consolidate" in `docs/operations/cnpg-cluster-inventory.md`. A new database is a `Database` in `pg-shared`.

## Minimal service contract

- ClusterIP Service and Gateway/internal HTTPRoute for a LAN app; no route for cluster-only API. Gateway/external is a **separately approved** capability with TLS/DNS, auth and network review.
- Declare CPU requests independently from CPU limits, using observed usage and workload latency. A missing request may inherit a declared limit. Right-size in PLT-53 after runtime metrics, not from dormant YAML.
- ESO / SOPS+age / Doppler secret delivery; no plaintext secrets in PR.
- Stateful storage deliberately chooses Longhorn class; CNPG/Barman or Velero/Kopia backup, ownership and restore test. Never prune a PVC as incidental cleanup.
- Exactly one scaling owner: fixed replicas by default, HPA for continuous appropriate signal, KEDA for justified queue/HTTP scaling, ARC for CI runners, Sandbox controller for SandboxClaims.

## Tests and delivery

1. Add the app: `k8s/applications/<domain>/<app>/` with `argocd-app.yaml` + `kustomization.yaml`, `- <app>` in `k8s/applications/<domain>/kustomization.yaml`, the folder in `AFFECTED_APPLICATION_ROOTS` (`scripts/affected-tests.conf`); exact steps in `.agents/skills/deploy-a-service/SKILL.md` (section Files). Run `bash scripts/check-argo-app-descriptors.sh`, `kustomize build --enable-helm k8s/applications/<domain>/<app>`, `mise run check` and `mise run inventory`; verify the app is in `appDescriptorRoots` and `activeKustomizationDirs`.
2. PR: identify the Argo Application owner, namespace, resources/limits, DNS/TLS exposure, ingress/egress, state/backup, rollout/rollback and agent test-result evidence.
3. Independent review and CI before merge. After merge prove **separately** STATIC, RECONCILED (Argo), RUNTIME (Pods/Services/routes) and USER if applicable. Follow `.agents/skills/cluster-investigation/` and `mise run status-app <app>`.
4. Retirement: delete the app folder, its line in the domain `kustomization.yaml` and in `scripts/affected-tests.conf`. Removing `argocd-app.yaml` never deletes the live resources (`preserveResourcesOnDeletion`); `scripts/argo-orphan-inventory.sh` (read-only) lists what stays. Before that, remove imports before deleting old manifests, classify retained state separately, check Argo prune ownership and existing PVC/PV and backup inventory. Never infer permission to erase data. Authentik keeps an application and its provider after you remove them from the blueprints: add both to `k8s/infrastructure/auth/authentik/extra/blueprints/apps-retired.yaml` (`state: absent`) and keep their lines in `authentik-objects.inventory.tsv`; `npm run check:authentik-retirements` enforces it.

### Objets sensibles

`scripts/policy-check.sh` demande que certains objets du rendu figurent dans `policy/sensitive.tsv` : droits, routes
publiques, exceptions de politique, ressources payantes (règles : `policy/static/sensitive.yaml`). Un objet ajouté ou
modifié donne `SENSITIVE_OBJECTS=FAIL` et son nom. Lancer `bash scripts/check-sensitive-objects.sh --update`, commiter
le registre avec le manifeste, et laisser la PR en brouillon : son merge revient à Paul. Une montée de chart qui change
des droits suit la même règle. Le retrait d'un volume est jugé par `stateful-plan`.
Quand le contrôle passe, la CI nomme les objets inscrits par la PR (annotation et résumé du job `npm check`).
Un nouveau chemin déployé par Argo CD doit être couvert par une racine de `scripts/check-sensitive-objects.sh`.

## Existing exception (2026-10-21)

The former `k8s/applications/restore` ApplicationSet path (absent from Git) was removed from the ApplicationSet; the ApplicationSet uses `preserveResourcesOnDeletion`, so any live `apps-restore` Application keeps its resources and needs a separate operator decision. Listmonk and Twenty have no Git manifest and no Argo Application; their Released `Retain` PVs (for example `twenty/twenty-postgresql-1`) are data to keep. Paperclip has no Git manifest; its Released `Retain` PV `paperclip-data` still holds rollback data. Dormant manifest deletion remains subject to an operator decision.
