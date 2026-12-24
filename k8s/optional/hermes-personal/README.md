# Hermes Personal Agent — first tenant rollout

**État au 24/12/2026 : arrêté** (`replicaCount: 0`, PLT-1057). Les données (PVC, sauvegardes, clés, comptes, route) sont gardées. Retour arrière : revert du commit, puis synchronisation manuelle **sans prune**. La suite de ce document décrit l'instance en marche.

**First tenant staged**: the root (k8s/bootstrap/argocd-root, PLT-394) imports the Hermès AppProject and
ApplicationSet. Opaque tenant `t-6e91c2a8` is prepared in Git; it becomes a running user agent only
after the isolated Agentgateway key, Authentik policy and Argo reconciliation are verified.

See the [canonical personal-agent contract](../../../website/docs/operations/hermes-personal-agent.md).

Tenant Applications use the upstream MIT chart
[`jyje/hermes-agent-helm`](https://github.com/jyje/hermes-agent-helm), pinned to
chart `1.31.0` and Hermes `v0.23.6`. No chart code is vendored or forked. The
chart owns the Deployment, Service, ServiceAccount, ExternalSecret and native
non-root `persistence.subPath` preparation. Existing PVC, Authentik, Cilium,
HTTPRoute and managed-config resources remain explicit tenant resources.

Each pod has one long-running Hermes container: `gateway run` serves the native
Webapp and runs scheduled work in the same process. The standalone Dashboard
is disabled for this deployment. Hermes v0.23.6 documents both interfaces and
does not mark the Dashboard deprecated. The PVC root is mounted only by ordered init containers;
the runtime mounts the UID-owned `hermes-home` subdirectory at
`/opt/data/hermes-home`. Helm sets one `HERMES_HOME` value and the template adds
one `HOME` plus `HERMES_MANAGED_DIR`. These are rendered claims; runtime
confirmation remains tracked in PLT-775.

Each generated Argo Application has one Helm release,
one namespace and one single-writer Longhorn PVC. The official Hermes `v0.23.6`
image is pinned to the Docker Hub multiarch index digest
`sha256:0baca7f8fc79c3cac0b06d3537e8d2e98b5ee1283f2d7d73a763d42cabfa579b`.
Hermes sends inference only to the private Agentgateway endpoint using a
tenant-specific gateway key injected by External Secrets. Its Home Assistant
MCP client uses the canonical internal Gateway hostname and `/paul-hermes/mcp`
route, with Hermes Webapp OAuth PKCE and the existing per-profile audience/ACL.
The direct `mcp-gateway` Service is intentionally not an allowed path. ntfy
publishing uses a tenant-specific, topic-only user and an ESO-mounted secret.
Hermes leaves `NTFY_TOPIC` unset and uses its native standalone sender for
notifications, so it does not start the ntfy inbound subscription. On Hermes
v0.23.6, the custom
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

An end user signs in via **Authentik** and only sees their own Hermes Webapp/Chat.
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
tenant's Hermes runtime Secret. The Webapp/OIDC state and agent data live in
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
5. Confirm Cilium permits exact DNS names, Authentik, Agentgateway, the
   canonical MCP Gateway route, KEDA SearXNG and the ntfy Gateway route; verify
   Webapp login, OAuth callback, socket and API authentication. SearXNG stays
   at one replica: its 25m CPU/128Mi memory request is small, and Hermes
   v0.23.6's 15-second client timeout is shorter than KEDA's 120-second
   readiness window. External fallback stays disabled.
6. Verify Argo reconciles the tenant Application, Authentik provider and
   application bindings; use a second synthetic identity to prove denial and
   the tenant owner's identity to prove login. The route is internal-only, but
   its existence alone is not evidence that the Webapp is authenticated.
7. Restore one synthetic PVC. Measure resource use and recovery before storing
   personal data; do NOT assume 20–30 tenants are qualified.

## Safe pilot settings

- Cilium denies cross-tenant egress; Hermes has exact DNS allowlists and only
  the Agentgateway, Authentik, MCP, KEDA SearXNG and ntfy Gateway routes needed
  by the pilot. The Hermes key has
  its own model allowlist and configurable 5,000,000-token daily cap; upstream
  subscription quota is shared and a per-key budget is not a reservation.
- Authentik, MCP and ntfy use exact HTTPS FQDNs through the internal Gateway;
  Cilium separately permits the existing in-cluster Authentik server endpoint
  on TCP 9000. There is no generic Gateway VIP CIDR, direct MCP Service route,
  general private-network egress or world HTTPS egress.
- Hermes v0.23.6's SearXNG `httpx` request sends
  `Host: keda-add-ons-http-interceptor-proxy.keda.svc.cluster.local:8080`.
  The Cilium HTTP rule accepts the host with its explicit port, while KEDA
  v0.16 routes on the hostname after stripping the port. The interceptor route
  has a 120-second readiness window but Hermes's client timeout is 15 seconds.
  SearXNG stays at one replica because its declared idle request is only 25m
  CPU/128Mi memory; this avoids an avoidable cold-search timeout. No external
  provider fallback is enabled.
- Hermes's ntfy adapter is duplex: defining `NTFY_TOPIC` starts a read stream.
  The personal tenant omits it and uses the native standalone sender with a
  write-only Basic credential scoped to the tenant topic.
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

## Native Webapp and scheduler

The upstream chart is pinned to the official Hermes `v0.23.6` image and runs
`gateway run` through `docker/entrypoint-dispatch.sh` as a child of a small shell
wrapper. This keeps the dispatcher off PID 1: the image's s6 preinit expects to
repair `/run` ownership, which is unavailable with the restricted non-root,
read-only-root-filesystem profile. The main and sidecar containers must not
launch duplicate gateway processes or use different Hermes homes. Its native
gateway Webapp is enabled in the managed configuration
on port **9119**, reusing the existing Service and container port during the
chart migration with ServerSideApply. The Service, HTTPRoute and Cilium ingress
rule target that port. The chart values set `dashboard.enabled: false`; this is
the expected effect, not proof of the running pod's state. The exact 1.31.0
render passed a server-side dry-run against the existing Service and Deployment
using field manager `argocd-controller`, with one `webapp` port and one HTTP
readiness handler. This proves API validation for those objects, not a live
rollout. After reconciliation, verify the live container ports and test the
Webapp and Authentik callback before claiming runtime status.
Hermes v0.23.6 documents both interfaces and does not deprecate the Dashboard.
The Webapp is selected because it serves the Desktop workspace through the same
gateway process that runs scheduled work, with one `HERMES_HOME` and no custom
dashboard or scheduler sidecar.
The readiness probe keeps the existing `/api/status` HTTP check on the named
`webapp` port. Reusing the existing port name and probe handler prevents the
old Deployment fields from merging into duplicate ports or probe handlers;
this check proves only that the Webapp listener responds, not that Authentik
login or a chat works.

The interfaces are not endpoint-compatible. The Dashboard served its management
UI and embedded TUI chat through routes including `/api/pty` and `/api/ws` on
9119. The native Webapp uses the same port number as its separate gateway
listener and uses gateway chat/session APIs with its own frontend. Both use the
self-hosted OIDC provider configured under `dashboard.oauth.self_hosted` and the bounded
`dashboard.trusted_proxies` list. The Webapp requires `webapp.public_url` for
the external HTTPS origin and callback construction; `dashboard.public_url`
does not configure that listener. Its OAuth callback is `/auth/callback` on
the Webapp origin. No Dashboard-only client or monitor should be assumed to work
against the Webapp endpoints.

The surfaces differ: the Dashboard centers on management (settings, API keys,
sessions, metrics) and its browser TUI. The Webapp exposes Desktop workspace
features such as sessions/profiles, messaging, artifacts, scheduled jobs, file
tree, Git review, previews and terminal rail. These are upstream feature
descriptions, not proof that each feature is enabled or qualified in this tenant.
The migration intentionally chooses the Webapp for daily chat and native
scheduling; it does not claim complete feature parity with the Dashboard.

This changes the packaging contract, not the proof level: Authentik login,
callback, Webapp chat/socket, two browser exchanges and persistence after restart remain
runtime gates. A readiness probe or a rendered `webapp:` block alone does not
prove an authenticated conversation.

### PVC home migration behavior

The Deployment uses `Recreate`, so the prior writer stops before init
containers run. The upstream `prepare-hermes-home` init mounts the PVC root at
`/pvc` and creates the UID-10000 `hermes-home` subdirectory first. The targeted
migration init then reads that same root and prepares the destination by an
atomic same-volume rename; runtime mounts only `hermes-home` at
`/opt/data/hermes-home`. A fresh PVC starts from the chart-created empty
directory. Existing files are copied, not removed; the original root remains
available for recovery. A partial staging directory from an interrupted copy
is retained and resumed in place only when it is UID-owned, has the exact
in-progress marker, and contains only paths and file prefixes from the
preserved source. The migration compares the completed staged tree with the
source before writing the completion marker and performing the atomic rename.
Safe relative symlinks are copied, absolute or escaping links are rejected,
SQLite files receive `quick_check`, and the completion marker makes subsequent
starts idempotent. Interruptions before completion-marker creation, before the
rename, or after the rename but before progress-marker cleanup are restart-safe.

An existing non-empty `hermes-home` without the marker is deliberately rejected
without changing it. The only unmarked destination accepted is an empty
directory owned by UID 10000, created by the upstream prepare init. An unmarked
directory containing data is not treated as a partial success; preserve the
PVC and backup, inspect the source and retained stage, and use a reviewed
recovery action. A malformed marker, stage path or file that does not match the
source fails closed and leaves both intact. Do not delete the PVC or infer
completion from an unmarked directory. The isolated migration tests exercise
empty, interrupted, resumed, marker-boundary, atomic-rename and refusal paths;
they do not claim a live PVC migration occurred.

### Chart comparison

| Candidate | Result for this tenant |
|---|---|
| [`jyje/hermes-agent-helm`](https://github.com/jyje/hermes-agent-helm) `1.31.0` | Selected. MIT, exact `v0.23.6` app version, official image, existing-claim/subPath support, non-root home preparation, OIDC, Webapp, ESO values and raw resources. Its release CI includes KinD install and Hermes doctor/chat checks. |
| [`bjw-s-labs/helm-charts`](https://github.com/bjw-s-labs/helm-charts) app-template `5.3.0` | Flexible and Apache-2.0, but requires app-specific config, auth, ESO, Webapp, migration and home-preparation resources. Its rendered Deployment selector adds an immutable controller label absent from the existing Deployment; SSA server dry-run rejects an in-place update. |
| Pilot chart formerly in this repo | Rejected. It duplicates upstream deployment/bootstrap plumbing and the blocking review found init-order/path defects. Keeping it would add more local code and maintenance. |

The selected chart was rendered with the exact image digest, passed Helm lint,
and passed Kubernetes server-side dry-run with the Argo field manager against
the existing tenant namespace. Those checks do not deploy resources. The chart
package from its Helm repository matched the downloaded package byte-for-byte.
The app-template dry-run was non-mutating and rejected the immutable Deployment
selector. No production release was applied for this comparison.

Authentik uses a public authorization-code PKCE client, so it has no client
secret. Its application is bound to the tenant's dedicated owner group and the
explicit `authentik-admins` breakglass group. The synthetic user stays outside
both. No browser route should be published before the denial path is proven.

The upstream chart's complete test suite, including its PostSync doctor hook,
is disabled for this tenant. The hook requires a chart-seeded `config.yaml` in an isolated `EmptyDir`, while the
tenant keeps chart bootstrap disabled so its PVC migration can validate and
preserve the existing home before application startup. Enabling bootstrap
would run the chart seed init before the migration init and can make a fresh,
unmarked home fail closed. Verify this tenant through the Deployment health
check and authenticated Webapp runtime recipes instead of that isolated hook.

Upstream v0.23.6 references:
https://github.com/NousResearch/hermes-agent/blob/v0.23.6/website/docs/user-guide/features/web-dashboard.md
https://github.com/NousResearch/hermes-agent/blob/v0.23.6/website/docs/user-guide/features/cron.md
