# GitHub Actions Runner Controller — staged GitOps pilot

**Deployment is explicit.** The live cluster reconciles this directory through the root ApplicationSet; changes still require the normal PR, Argo and runtime gates below. No direct `helm install` is part of the operating model.

Upstream reference: https://github.com/actions/actions-runner-controller (official `gha-runner-scale-set-controller` and `gha-runner-scale-set` charts, pinned to 0.15.0). Legacy RunnerDeployment is intentionally not used.

## Components

- `arc-systems` namespace: Helm controller, chart-managed service account and cluster RBAC. The 0.15.0 controller render creates `arc-gha-rs-controller`.
- `arc-runners` namespace: repository-scoped ephemeral runner scale sets, declared in the sibling `github-actions-arc-*` directories. The Factory scale sets `factory-ci-arc` and `factory-ci-arc-light` were removed with the Factory (PLT-478). The namespace ResourceQuota still bounds total concurrent CI pods.
- ESO secret `arc-github-app`: dedicated GitHub App credentials, provisioned through existing Doppler ClusterSecretStore; keys `APP_GITHUB_ARC_ID`, `APP_GITHUB_ARC_INSTALLATION_ID`, `APP_GITHUB_ARC_PRIVATE_KEY`.
- Runner pods: non-privileged, no mounted Kubernetes API token, pinned runner image, cpu/memory/ephemeral-storage limits. Scale sets stay on the official runner digest. The optional Cilium policies allow only DNS and the GitHub HTTPS domains required by the pilot.

## Pinned artifacts and GitHub App contract

- Controller chart `0.15.0`: `sha256:20a369215b8c2ed981c4c0c75e56e6009564d51fffcbbd314d5da0ef82de253a`.
- Runner scale-set chart `0.15.0`: `sha256:bdfdad17cf8e45ae064c73ed6764f0c75d4bf71a6e2912e6363a43d6dfc787de`.
- Rollback runner image `ghcr.io/actions/actions-runner:2.338.0`: `sha256:4ffadc0002b2581327e06101fc8c06cd189232baf79fe561fac9caeb76f5e807`.
- For repository-scoped registration, the dedicated GitHub App needs Repository `Administration: Read and write` and `Metadata: Read-only`. Organization `Self-hosted runners: Read and write` is only needed for organization-scoped registration. The existing ARC App is acceptable only after its installation is restricted to `factory-platform`, `homelab-infra` and `website` (PRD-28, decision of 15/11/2026); the retired Atlantis App, the IaC, Factory source-control and Codex Connector Apps are never reused.

## Common runner image (arc-ci-runner)

All scale sets run `ghcr.io/smadjapaul/arc-ci-runner` (`images/arc-ci-runner`): the official runner plus the repositories' toolchain (mise.lock, Node 22/24/26 in the Actions tool cache, Playwright Chromium, claude CLI), so jobs download nothing. It replaces `homelab-infra-ci-runner` and `website-ci-runner`. Bump: merge the image change (workflow `Build and Push Docker Images`), then pin the published digest in each scale set's `runner-application.yaml`. A tool missing from the image is still downloaded by setup-node or mise (slower, never broken).

## website scale set (PRD-28)

`website-ci-arc` (`k8s/optional/github-actions-arc-website`, Application `apps-arc-website-ci`) serves `SmadjaPaul/website` only, min=0/max=1, in its own namespace `arc-runners-website` (PSA restricted, ResourceQuota 1 pod / 250m requests, default-deny egress limited to DNS, GitHub and `registry.npmjs.org`). It does not use the `arc-runners` quota or policies. The runner image is `ghcr.io/smadjapaul/website-ci-runner` (`images/website-ci-runner`: Node, pnpm and Chromium inside, nothing private). Secrets of website jobs stay GitHub Actions secrets; the App secret is only read by the controller and listener. Design: `docs/architecture/website-on-arc.md` in homelab-infra. Prerequisite owner action: add `website` to the ARC App installation (GitHub, Settings, Applications). Later phases add egress hosts by PR from observed Hubble drops.

## kube-ops PR CI scale set (PLT-442)

`kube-ops-pr-ci-arc` (`k8s/optional/github-actions-arc-kube-ops-pr`, Application `apps-arc-kube-ops-pr-ci`) runs the kube-ops jobs that used GitHub-hosted runners (La Suite WOPI scenarios) and the `local` job of `arc-ci-runner-drift.yaml`, min=0/max=2, in namespace `arc-runners-kube-ops-pr`. No Kubernetes token is mounted (`automountServiceAccountToken: false`, no ServiceAccount, API server not allowed by the Cilium policy), unlike `kube-ops-ci-arc` which keeps its read-only token for post-merge jobs. Egress: DNS, GitHub, ghcr.io, registry.npmjs.org and the Helm chart repositories rendered by v1-contract. Image: `arc-ci-runner`. Rollback of the job switch: set `runs-on: ubuntu-latest` again.

## agent-harness scale set

`atlas-ci-arc` (`k8s/optional/github-actions-arc-atlas`, Application `apps-arc-atlas-ci`, PLT-701) serves the private repository `SmadjaPaul/Atlas` only, min=0/max=1, ephemeral, in its own namespace `arc-runners-atlas` (PSA restricted, ResourceQuota 1 pod, default-deny egress limited to DNS, GitHub and PyPI). Its only job is the daily `knowledge-publish` workflow (decisions, AI resources and TechDocs read by RHDH); GitHub-hosted runners stay blocked by the account billing failure. Same pattern as the website scale set. Prerequisite owner action: add `Atlas` to the ARC App installation (GitHub, Settings, Applications, ARC App, Configure, Repository access).

`devices-ci-arc` (`k8s/optional/github-actions-arc-devices`, Application `apps-arc-devices-ci`, PLT-943) serves the private repository `SmadjaPaul/devices` only (workflow `CI`), same pattern and bounds as `atlas-ci-arc`: min=0/max=1, own namespace `arc-runners-devices`, egress limited to DNS, GitHub, PyPI and `mise.jdx.dev` (mise bootstrap of `./bin/mise`). Prerequisite owner action: add `devices` to the ARC App installation.

`orilue-ci-arc` (`k8s/optional/github-actions-arc-orilue`, Application `apps-arc-orilue-ci`, PLT-1182) serves the private repository `SmadjaPaul/Orilue` only (workflows `CI` and `dbt`), same pattern and bounds as `devices-ci-arc`: min=0/max=1, own namespace `arc-runners-orilue`, egress limited to DNS, GitHub, PyPI, `conda.anaconda.org` (PostgreSQL 18) and `public.cdn.getdbt.com` (dbt driver). The image build stays on GitHub-hosted runners (it needs Docker). Prerequisite owner action: add `Orilue` to the ARC App installation.

`agent-harness-ci-arc` (`k8s/optional/github-actions-arc-agent-harness`, Application `apps-arc-agent-harness-ci`) serves the private repository `SmadjaPaul/agent-harness` only, min=0/max=3 (PLT-607), ephemeral, in its own namespace `arc-runners-agent-harness` (PSA restricted, ResourceQuota 4 pods shared with the agents scale set (max 1), default-deny egress defined by the CiliumNetworkPolicies of that directory). Workflows use `runs-on: agent-harness-ci-arc`; GitHub-hosted runners are blocked by the account billing failure. Same pattern as the website scale set. Prerequisite owner action: add `agent-harness` to the ARC App installation (GitHub, Settings, Applications, ARC App, Configure, Repository access).

## Blocking gates before activation

1. Ensure pinned chart 0.15.0 exists and Helm renders with pinned release names: the actual generated controller ServiceAccount is `arc-gha-rs-controller`, matching `controllerServiceAccount.name` in the scale set.
2. Review AppProjects `applications` and `infrastructure` for permissions to install these namespaced and cluster-scoped resources. CRDs must be installed before the scale set.
3. Verify Pod Security admission: the *runner* should be restricted. The controller chart might need separately reviewed security permissions.
4. Inspect Talos node capacity and deployment disruption risk on this single-node cluster. The three-runner setting requires 1.05 CPU/2.3Gi requests and 9 CPU/9Gi limits across three pods; keep the quota aligned with those bounds.
5. Restrict the existing ARC App installation to the repositories that still have a scale set, then verify the live permissions and installation ID. If that cannot be done, provision a separate ARC App instead. Never reuse the Factory source-control GitHub App or store keys in Git.
6. Design/test egress policy for GitHub endpoints and DNS. The controller and listener need GitHub API outbound access. The staged policies are narrow FQDN policies and must be observed in Cilium audit mode before enforcement.
7. Fully qualify non-privileged runner image and version pinning, chart values, and the behavior of `automountServiceAccountToken: false` with the chosen template.
8. After the scale set is live, change only the homelab-infra static workflow to `runs-on: homelab-infra-ci-arc` and confirm the private-repository job can be scheduled despite the Hosted runner billing block. Factory workflows and required checks are **not** modified.
9. Test one disposable no-secret job, exact SHA check, scale 0→1→0 and verify cleanup/no worktree residue; then discuss service-container support.
10. Qualify Cilium/Talos isolation: do not run untrusted PR contributions against production until escape and RBAC exposure risks are assessed. Even nonprivileged runners share the Talos kernel.

## Known restrictions

- Neither DinD privileged nor `ACTIONS_RUNNER_REQUIRE_JOB_CONTAINER=false` in Kubernetes mode is acceptable in this pilot.
- ARC scales runner pods to zero, **not** the controller and listener.
- The host is an existing single-node Talos cluster; do not confuse pod autoscaling with machine autoscaling.
- OCI/Cloud Build remain options for external builders and cluster disaster-recovery CI.
- The Oracle pilot PR `SmadjaPaul/homelab-infra#141` remains independent and draft.

## Steps for qualification

Run Helm/Kustomize offline validation and a security review; capture the exact chart digests. After the dedicated app is installed, Doppler keys are Ready, and network policy is observed, review the explicit activation PR wiring this root to Argo. No direct `helm install`, no uncontrolled credentials, no forced merge, no GitOps bypass.

Report `ARC_CHART_RENDER`, `CONTROLLER_SA_MATCH`, `POD_SECURITY`, `ARC_GITHUB_APP_READY`, `NETPOL`, `TALOS_CAPACITY`, `PRIVATE_JOB_CHECK_SHA`, `SCALE_TO_ZERO`, `FIRST_DEPLOYMENT_AUTHORIZED`.
