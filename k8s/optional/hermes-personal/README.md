# Hermes Personal Agent — first tenant rollout

**First tenant staged**: the root (k8s/bootstrap/argocd-root, PLT-394) imports the Hermès AppProject and
ApplicationSet. Opaque tenant `t-6e91c2a8` is prepared in Git; it becomes a running user agent only
after the isolated Agentgateway key, Authentik policy and Argo reconciliation are verified.

See the [canonical personal-agent contract](../../../website/docs/operations/hermes-personal-agent.md).

This repository contains a small, purpose-built Helm chart at [`chart/`](chart/)
for the Hermes v0.23.6 personal-agent pilot. It emits only the tenant's
Deployment, Service, ServiceAccount, bootstrap ConfigMap, and explicitly
provided `extraObjects`. The chart mounts the UID-owned `hermes-home`
subdirectory at `/opt/data` in both long-running containers; migration init
containers see the PVC root at `/opt/data`. The chart sets unique
`HERMES_HOME=/opt/data` and `HOME=/opt/data/home` env entries for the dashboard,
and the sidecar declares the same paths. These are rendered configuration
claims; runtime confirmation is recorded separately in PLT-775.

Each generated Argo Application has one Helm release,
one namespace and one single-writer Longhorn PVC. The official Hermes `v0.23.6`
image is pinned to the Docker Hub multiarch index digest
`sha256:0baca7f8fc79c3cac0b06d3537e8d2e98b5ee1283f2d7d73a763d42cabfa579b`.
Hermes calls only the private Agentgateway endpoint using a tenant-specific
gateway key injected by External Secrets. On Hermes v0.23.6, the custom
provider reads that key through `model.key_env` for the configured
`model.base_url`; it does not need the ambient `OPENAI_BASE_URL` mechanism.
That environment variable is only needed when pairing an implicit
`OPENAI_API_KEY` with a custom endpoint. Hermes requests the stable capability
`personal/default`; Agentgateway initially maps that alias to MiniMax-M4.
Hermes pins `model.context_length` to 1,000,000 because the capability alias is
not a provider model ID from which Hermes can infer M4's window. This matches
MiniMax's advertised M4 context window; it is separate from the tenant's
5,000,000-token daily gateway budget.
Hermes has no automatic provider fallback, so an exhausted quota fails closed
instead of switching to PAYG or sharing a Factory identity. PLT-739 already
records a successful real `text/strongest` request on 2026-12-05 through the
existing Token Plan key, with the shared quota window moving from 100% to 99%
and no PAYG fallback. Exact billing attribution remains NOT_PROVEN. This is
evidence for M4 entitlement and the existing route; the new Hermes to
`personal/default` path still needs its own runtime request.

## Vision and onboarding

An end user signs in via **Authentik** and only sees their own Hermes Dashboard/Chat.
A provider/application per user must bind **only that identity** (and explicit
breakglass admins) to the corresponding issuer and PKCE client; a generic
"family" OIDC binding is NOT sufficient. The Hermes dashboard and Webapp both
give their authenticated account access to the entire **instance**.

We must not treat Hermes profiles as tenant boundaries. All per-user tokens,
Google OAuth, MCP, memory, sessions, scheduled jobs, and workspaces stay in
their tenant namespace/PVC. The agent has no Factory, GitHub admin, Docker
socket or Kubernetes API access.

The current pilot admission tool is administrator-controlled:

```sh
python3 k8s/optional/hermes-personal/manage_tenants.py validate
python3 k8s/optional/hermes-personal/manage_tenants.py enroll t-a1234
python3 -m unittest discover -s k8s/optional/hermes-personal -p 'test_*.py'
```

Each registry row carries a `dailyTokenBudget` (whole tokens, `1` to
`1000000000`). Set it with:

```sh
python3 k8s/optional/hermes-personal/manage_tenants.py budget t-6e91c2a8 5000000
```

The command updates the registry, generated ApplicationSet and that tenant's
Agentgateway `Tokens` budget together. The first tenant uses 5,000,000 tokens
per rolling 24 hours; this is a per-key cap, not a reservation of upstream
MiniMax capacity.

It stores **opaque tenant identifiers only**, never names, e-mails, subjects,
credentials or medical data. The generated Agentgateway key is not stored in
Git; it is copied through the `k8s-agentgateway` ClusterSecretStore to the
tenant's Hermes runtime Secret. The dashboard/OIDC state and agent data live in
the persistent tenant home. It re-renders an ApplicationSet as JSON (valid
YAML). PLT-775 admits the first opaque tenant; broader onboarding still needs
reviewed automation. The final PLT-159 flow must automate
approved Authentik onboarding and a reviewed GitOps admission, without manual
YAML authoring for new family members.

## Required gates before the FIRST tenant

1. Re-render the pinned chart and image; prove service port, probes, PVC, config,
   and Cilium policy against v0.23.6.
2. Create a public PKCE Authentik client/provider for the opaque tenant ID and
   bind its application only to that user's dedicated group (plus explicit
   breakglass admins). A family group is not sufficient.
3. Use a second synthetic Authentik identity, outside that group, to prove the
   OIDC application denies access before creating an internal HTTPRoute.
4. Prove Hermes' custom OpenAI-compatible provider sends its tenant Agentgateway
   key only to the configured gateway origin and uses `personal/default` with no
   provider fallback. Reuse PLT-739's 2026-12-05 M4 request evidence; qualify
   the distinct Hermes to `personal/default` path with a real request. Exact
   billing attribution for the prior M4 request remains NOT_PROVEN.
5. Confirm Cilium permits only DNS, Authentik and the existing Agentgateway
   service; verify dashboard login, callback, WebSocket and API authentication.
6. Verify Argo reconciles the tenant Application, Authentik provider and
   application bindings; use a second synthetic identity to prove denial and
   the tenant owner's identity to prove login. The route is internal-only, but
   its existence alone is not evidence that the dashboard is authenticated.
7. Restore one synthetic PVC. Measure resource use and recovery before storing
   personal data; do NOT assume 20–30 tenants are qualified.

## Safe pilot settings

- Cilium denies cross-tenant egress; only DNS, Authentik HTTPS and the existing
  Agentgateway service are enabled for the initial pilot. The Hermes key has
  its own model allowlist and configurable 5,000,000-token daily cap; upstream
  subscription quota is shared and a per-key budget is not a reservation.
- Authentik OIDC discovery resolves through the internal Gateway VIP
  `10.0.20.192`; tenant policy therefore allows that VIP on TCP 443 and the
  Authentik server endpoint on TCP 9000, alongside the exact discovery FQDN.
  This supports the Gateway hairpin without granting general private-network
  or world HTTPS egress.
- No direct external Google, Matrix or wellness egress until PLT-160 with
  individual scoped credentials and separate audited allowances.
- Local terminal/code execution/browser toolsets are disabled for the initial
  pilot. Introduce a separate sandbox before granting autonomous code execution.
- No backup/cleanup is automatically destructive; verify application data,
  Longhorn policies, retention, restore and offboarding before expansion.
- No public HTTPRoute. Namespace names derive from opaque IDs; Authentik apps
  enforce identity bindings. A guessed URL is never an access control.

Companion tickets: PLT-159 (provisioning/auth), PLT-160 (connectors), PLT-161
(Factory handoff), PLT-162 (runtime E2E + old coach cleanup).

## Runtime correction: dashboard is not the messaging gateway

The pinned community chart defaults to `args: [gateway, run]` while the
official Hermes v0.23.6 browser UI is launched via:
`hermes dashboard --host 0.0.0.0 --port 9119 --no-open`.

The tenant Helm values override `args` explicitly, expose Service port
**9119**, and set `dashboard.public_url` for OAuth callbacks. The previously
configured `webapp.enabled / webapp.port: 9120` was not the documented v0.23.6
dashboard entrypoint. The startup/readiness probes call `/api/status`; this
is a public readiness endpoint **not** a login/auth check. OIDC/WebSocket
security must be proven separately.

The dashboard process **does not replace** the long-running task scheduler
(`hermes gateway run`). They run as two containers in the same pod, mounting the
same single-writer PVC and `HERMES_HOME`; the isolated v0.23.6 image check kept
both processes running through a scheduler heartbeat and found no SQLite lock
or fatal errors. Restart recovery and a real scheduled job still require
runtime qualification. Scheduler jobs and local result delivery are upstream
capabilities; no custom scheduler or external notification connector is enabled
in the pilot.

### PVC home migration behavior

The pod uses `Recreate`, so the prior writer is stopped before init containers
run. `seed-hermes-defaults` and then `migrate-hermes-home` mount the PVC root;
the application and scheduler mount only `hermes-home` as `/opt/data`. A fresh
PVC is seeded and receives a UID-owned destination. A partial staging directory
from an interrupted copy is removed on the next start and copied again; the
source tree is retained. The final directory rename is atomic within the PVC.
Safe relative symlinks are copied, absolute or escaping links are rejected,
SQLite files receive `quick_check`, and the completion marker makes subsequent
starts idempotent.

An existing `hermes-home` without the marker is deliberately rejected without
changing it. That is a fail-closed state, not an automatic recovery: preserve
the PVC and backup, inspect source and destination, and use a reviewed recovery
action before retrying. Do not delete the PVC or infer completion from an
unmarked directory. The isolated migration tests exercise empty, interrupted,
resumed, and refusal paths; they do not claim a live PVC migration occurred.

Authentik uses a public authorization-code PKCE client, so it has no client
secret. Its application is bound to the tenant's dedicated owner group and the
explicit `authentik-admins` breakglass group. The synthetic user stays outside
both. No browser route should be published before the denial path is proven.

Upstream v0.23.6 references:
https://github.com/NousResearch/hermes-agent/blob/v0.23.6/website/docs/user-guide/features/web-dashboard.md
https://github.com/NousResearch/hermes-agent/blob/v0.23.6/website/docs/user-guide/features/cron.md
