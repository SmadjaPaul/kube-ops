# Mastra Factory — deployed, not yet qualified for autonomous use

> **Retrait en cours (PLT-478, mandats 39 et 40).** La route publique du webhook
> GitHub est retiree et la protection de prune des ressources visees est levee.
> Les gestes d'activation decrits plus bas ne sont plus a faire.

The previous 'STAGED, NOT ENABLED' instructions became obsolete when Factory
was deployed. The current parent `k8s/applications/platform/kustomization.yaml`
**already includes** `mastra-factory` at one replica. Do **not** repeat the
old activation, remove the deployment or deploy a second Factory.

Latest verified rollout (2026-10-14):
- `factory-platform@87efe11670758f7e6acdfa48819d058fd5390018`
- `kube-ops@a532a023cb31eb602c350b7023e3ad7a245daa25`
- `ghcr.io/smadjapaul/mastra-factory@sha256:f328cb9688ed1a5b3d5113b42413b946504afff7b9db426a3a824650b199658e`
- Argo Synced/Healthy; Pod Ready; HTTP `/health` 200; CNPG 1/1 healthy.

Those are **deployment** checks, not Factory Issue→PR E2E proof.

## Pending operator/security gates

1. Better Auth is the chosen Factory identity provider: email/password,
   no Authentik OIDC for Factory. Create the initial operator using the
   short-lived, token- and email-scoped bootstrap described in
   `factory-platform/mastra-factory/docs/better-auth-operator.md`.
   Disable bootstrap afterward. Validate sign-in, session persistence,
   unauthorized API access and isolation. **Do not grant Personal Agent access**
   until the security E2E is proven.
2. Factory model settings report no configured provider. The standalone
   `agentgateway` namespace exposes a private, budget-limited endpoint on
   port 4000 with `factory/fast` and `factory/code`. Configure the custom
   provider/default **inside an authenticated Factory session**; the model
   registry is not populated by Kubernetes env automatically.
3. A dedicated GitHub App must be created, installed only on authorized repos,
   and supplied through secrets. The signed webhook is
   `https://factory.smadja.dev/web/github/webhook`. It requires six variables:
   `GITHUB_APP_ID`, `GITHUB_APP_PRIVATE_KEY`, `GITHUB_APP_CLIENT_ID`,
   `GITHUB_APP_CLIENT_SECRET`, `GITHUB_APP_SLUG`, `GITHUB_APP_WEBHOOK_SECRET`.
   Do not ship a partial group or expose secrets in Git.
   A separate `smadja-factory-reviewer` App is injected through the same
   ExternalSecret as `GITHUB_REVIEWER_APP_*`. It has Contents read-only, Pull
   requests read/write and Metadata read-only, is limited to the selected
   repositories, is not registered as a second Mastra provider integration,
   and has no webhook secret. Its private key and OAuth client secret remain
   Doppler-only.
4. Upstream Factory documents that GitHub App installation tokens can fail
   for `gh` inside sandboxes. **Do not give agents a persistent classic PAT.**
   Verify scoped installation tokens with Git HTTPS/REST or a narrow, audited
   mediated transport, then prove a real clone, push and PR.
5. Kubernetes gVisor is available, but Factory-native SandboxClaim, replay
   and cleanup remain untested. Keep the sandbox Cilium default-deny policy.
6. Native Factory LLM call, Tempo trace, immutable harness lock at authenticated
   dispatch and Meta Loop Board approval are still runtime gates.

## Identity ownership

Factory owns its own Better Auth login and sessions, backed by its existing
CNPG storage. Authentik remains the identity provider for other applications
but does **not** own Factory accounts. The previously staged Factory-specific
OIDC blueprint has been removed because it was dormant and not selected.
No active Authentik blueprint or secret is modified.

## Release qualification: supervised V1

For application-only image revisions, the required release path is now
**static/CI + supply-chain evidence + supervised GitOps promotion +
post-deployment checks**, not a mandatory full isolated Better Auth/CNPG
clone. An isolated smoke that cannot boot without production secrets is
not a PASS; record the missing proof and use the bounded supervised
promotion gate when its risk classification permits.

The policy, required exclusions (DB/auth/lifecycle/destructive changes),
single-dispatcher guarantee, operator checkpoints, observed health,
and GitOps rollback procedure are in
`docs/operations/mastra-factory-supervised-promotion-v1.md`.

This policy does **not** make rollback automatic, does not grant an
exception to CI/review, and does not authorize a parallel Factory.
The first rollout using it requires active operator supervision.

## Deployment / rollback

Keep all image changes pinned to an immutable GHCR digest, through a targeted
`kube-ops` PR and Argo CD. Never `kubectl apply` an ad hoc substitute.
Avoid destructive CNPG/PVC changes and cleanup of restore-drill data without
explicit validation. CI unavailable for billing is not a successful test.

The O3 delivery path is deliberately one-way and digest-bound:

1. ARC CI qualifies the exact Factory source SHA.
2. Cloud Build publishes `candidate-<source-sha>`, records OCI/SBOM evidence,
   and promotes only the matching immutable `sha-<source-sha>` tag.
3. A GitOps PR updates only this Deployment with
   `scripts/promote-mastra-factory-digest.sh <source-sha> <digest>`.
4. Argo CD reconciles the merged kube-ops revision.

Until those external observations exist, `GITOPS_PR`, `ARGO_REVISION`,
`SMOKE` and `ROLLBACK` are **UNKNOWN**. A local manifest edit or a successful
static check is not runtime evidence.

Implementation and onboarding runbook:
`SmadjaPaul/factory-platform/mastra-factory/docs/operator-activation-gates.md`.
Official references: https://factory.mastra.ai/configure/auth ,
https://factory.mastra.ai/configure/models ,
https://factory.mastra.ai/configure/github .

## Authentik OIDC — dormant until Doppler credentials exist

Implementation: `factory-platform/mastra-factory/docs/authentik-oidc.md`.
The OIDC provider and optional env hook are versioned, but **no credential
was fabricated or activated during this PR**. Existing Better Auth sessions
remain valid, and absent OIDC credentials leave the default login unchanged.

Activation sequence:

1. Create distinct `APP_MASTRA_FACTORY_AUTHENTIK_OIDC_CLIENT_ID`
   (value `mastra-factory`) and `APP_MASTRA_FACTORY_AUTHENTIK_OIDC_CLIENT_SECRET`
   in Doppler, keeping both stable across namespaces.
2. Add `oidc-external-secret.dormant.yaml` to THIS kustomization's resources.
   Wait for ExternalSecret `mastra-factory-authentik-oidc` to become Ready.
3. Add `factory-oidc-external-secret.dormant.yaml` to
   `k8s/infrastructure/auth/authentik/extra/kustomization.yml`, add the
   matching `authentik-blueprint-factory-oidc` envFrom secret to the Authentik
   worker/server values, and add `blueprints/apps-factory.yaml` to the active
   ConfigMap generator. Verify Authentik blueprint successfully reconciles.
4. Verify Authentik discovery at
   `https://auth.smadja.dev/application/o/factory/.well-known/openid-configuration`,
   and strict callback
   `https://factory.smadja.dev/auth/api/callback/authentik`.
5. Promote a new Mastra Factory digest containing Generic OAuth before
   interpreting `/auth/api/oidc/login` as a supported login flow.
6. Prove allowed Authentik `admin` login, denied `dev` login, session
   continuity and correct organization and Factory settings access. Keep
   operator bootstrap fallback until recovery is validated.

Do not add the dormant ExternalSecrets before their remoteRef Doppler keys
exist: missing keys can degrade the Authentik rollout. Existing Factory
workload references the OIDC Secret as optional for this reason.

## Durable sandbox checkpoint S3 — V1 enabled with explicit IAM risk

Factory `origin/main` contains the PLT-109/PLT-24 checkpoint implementation.
The V1 GitOps wiring resolves the existing Hetzner credentials through
Doppler → ESO. The Deployment keeps the checkpoint `envFrom` optional so a
temporary ESO/provider failure fails closed and disables checkpoint capture;
it does not substitute another identity.

The required contract is:

| Doppler key | Factory variable | Policy |
| --- | --- | --- |
| `FACTORY_CHECKPOINT_S3_ENDPOINT` | `FACTORY_CHECKPOINT_S3_ENDPOINT` | HTTPS endpoint only |
| `FACTORY_CHECKPOINT_S3_REGION` | `FACTORY_CHECKPOINT_S3_REGION` | `fsn1` |
| `FACTORY_CHECKPOINT_S3_BUCKET` | `FACTORY_CHECKPOINT_S3_BUCKET` | `smadja-dev-homelab-backups` |
| `FACTORY_CHECKPOINT_S3_PREFIX` | `FACTORY_CHECKPOINT_S3_PREFIX` | `factory-checkpoints/v1` (no trailing slash) |
| `FACTORY_CHECKPOINT_S3_ACCESS_KEY_ID` | `HETZNER_S3_ACCESS_KEY_ID` | existing shared key, V1 risk accepted |
| `FACTORY_CHECKPOINT_S3_SECRET_ACCESS_KEY` | `HETZNER_S3_SECRET_ACCESS_KEY` | existing shared key, V1 risk accepted |
| `FACTORY_CHECKPOINT_INTERVAL_SECONDS` | `FACTORY_CHECKPOINT_INTERVAL_SECONDS` | at most `300` |

The active manifest remains named
`checkpoint-s3-externalsecret.dormant.yaml` for continuity with the prior
qualification work. It explicitly maps the existing shared `HETZNER_S3_*`
identity; it does not read or copy `cnpg-hetzner-credentials`. V1 reuses the
existing private bucket `smadja-dev-homelab-backups`, already used by CNPG,
Velero and Longhorn, under `factory-checkpoints/v1/`. The Factory config value
is the same prefix without a trailing slash because Factory rejects that form.
No new Hetzner project or bucket is created.

`IAM_ISOLATION=RUNTIME_FAIL — RISK_ACCEPTED_V1` is intentionally recorded.
Hetzner keys otherwise access every bucket in their project by default; a
prefix in the object name is not an IAM boundary. The shared key's effective
cross-prefix rights remain a residual risk and are not represented as
least-privilege isolation. Never probe production backups with write, read or
delete operations; use only disposable canaries under the Factory prefix.
Future work may replace this mapping with a dedicated key, but that is not a
V1 activation prerequisite under the accepted-risk decision.

The qualification contract and controlled claim-loss exercise are recorded in
`docs/operations/plt-109-plt-24-checkpoint-s3-qualification-2026-10-21.md`.
The runtime evidence is recorded separately in
`docs/operations/plt-109-plt-24-checkpoint-s3-runtime-evidence-2026-10-21.md`:
the disposable S3 transport and binding-refusal checks passed, but the shared
key failed effective prefix isolation. The claim-loss drill remains
`NOT_EXECUTED`; RPO and RTO remain `UNKNOWN`. Destructive checkpoint GC
remains inactive until live-reference protection is proven.
ESO activation alone is not runtime checkpoint proof; the post-merge ESO
reconciliation and a new authenticated Factory cycle remain to be observed.


### Hetzner shared-bucket handoff (PLT-109/24)

The Factory checkpoint S3 backend is **Hetzner Object Storage**, not Garage
local in V1. Its infrastructure source of truth is
`SmadjaPaul/homelab-infra/terraform/hetzner-object-storage/`,
tracked by infrastructure PR #143. That PR is closed without merge and its
separate-project proposal is obsolete; neither that PR nor this manifest
creates a project, bucket, policy or key.

- Bucket: `smadja-dev-homelab-backups`; region: `fsn1`; endpoint:
  `https://fsn1.your-objectstorage.com`; prefix:
  `factory-checkpoints/v1/`.
- The **seven** `FACTORY_CHECKPOINT_*` keys are delivered from
  Doppler `infrastructure/prd` by the active ExternalSecret
  `checkpoint-s3-externalsecret.dormant.yaml`; its two credential mappings
  intentionally resolve the existing `HETZNER_S3_*` names for V1.
- A dedicated Factory key remains a future hardening option. V1 uses the
  existing shared key and records the effective cross-prefix risk. Never probe
  write/delete permissions on CNPG, Velero or Longhorn objects. A key's
  default project-wide rights mean the path prefix alone cannot be claimed as
  a permission boundary.
- Before the runtime qualification, check bucket presence, effective shared
  key identity, negative read-only access, positive disposable put/get/list/delete within
  the Factory bucket, complete manifest/sha256, active-claim isolation, and
  bounded cleanup without deleting live references.
- This PR enables the checkpoint ExternalSecret through ESO. It does **not**
  alter workload replica count, enable destructive GC or run any SandboxClaim
  interruption.

Keep `S3_TRANSPORT=RUNTIME_PASS`, `S3_ISOLATION=RUNTIME_FAIL`,
`CLAIM_LOSS=NOT_EXECUTED`, `RPO/RTO=UNKNOWN` and `PLT-100=OFF` until the
post-merge ESO/Factory state and disposable claim-loss restore have been
observed. Do not confuse a passing transport fixture with a recovery test.
Treat OCI/Argo and the GitHub checks as separate evidence boundaries.
