---
sidebar_position: 20
title: Hermes personal agent deployment contract
description: Personal Hermes inference, identity, persistence, privacy and rollout gates
---

<!-- vale off -->

# Personal agent experience & authority contract — PLT-157/159/160/161

This is the **per-user product behavior**, not merely infrastructure.

**Stopped since 2026-12-24** (`replicaCount: 0`, PLT-1057); data is kept. The rest of
this page describes the instance when it runs. See `k8s/optional/hermes-personal/README.md`.

## Experience

A family member signs into their own Hermes Webapp, retains conversations and
memory across restarts, and chooses which tools to connect. The same agent can
reason, use approved skills, run permitted routines, and delegate engineering to
the separate Factory. No custom image is built for each member.

### Tasks to qualify (two consenting users, synthetic data first)

| Intent | Tools and owner | Approval boundary |
|---|---|---|
| Ask/search Gmail & Drive | Individual Google OAuth per tenant; least scopes | No token reuse between users |
| Draft/send an email | Same personal Google connection | Display draft + recipient, explicit send approval |
| Plan exercise and recovery | Per-user SparkyFitness read-only MCP | No medical raw logs to external LLM without consent |
| Plan 7-day meals, 2 batch-cooking sessions, groceries | Existing Mealie + portions; family sharing separately authorized | No recipe/menu writes without confirmation |
| Find a calendar slot | RustiCal/Google Calendar personal access | Propose first, confirm event mutation |
| Build an application | Single scoped Factory handoff API (not GitHub/K8s credentials) | User approves ticket; Factory approves engineering and deploy |
| Notifications/cron | Hermes native scheduler and Matrix personalized DMs | User opt-in, bounded cadence and budget |

## Tenant security (code + tests, not prompts alone)

- Tenant identifier is an opaque ID. Authentik must enforce a **one-to-one
  user subject ↔ allowed OIDC application/agent**; either the Webapp or Dashboard
  identity is an administrator **of that one instance**.
- A tenant must not see or mutate a sibling's OIDC, workspace, sessions, skills,
  tools, Google tokens, MCP tokens, resource URLs or events.
- Factory handoff must accept authenticated requesting tenant/user metadata,
  allow only submit/status/read/cancel of OWN work, and forbid arbitrary tools,
  secrets, github tokens and repository mutation from the tenant.
- Log sensitive operations with minimal metadata. No email bodies, medical
  records, calendar descriptions, access tokens or unredacted model prompts.
- The initial chart disables terminal/code/browser tools pending external
  sandbox isolation. Later sandbox enablement must not add K8s API or mounted
  host/Factory credentials; use explicit egress and approval gates.
- An LLM gateway's model access **does not** grant authority to tools.
  Provider retention/processing and tenant budgets must be verified before
  personal Gmail or wellness data enters prompts.

## Inference isolation

- Every personal tenant has its own Agentgateway API key, allowed-model list,
  configurable rolling-24h token cap and usage identity. Factory credentials
  and model defaults are not reused. The first tenant is set to 5,000,000
  tokens/day; `python3 k8s/optional/hermes-personal/manage_tenants.py budget
  <tenant-id> <tokens>` updates its registry, generated ApplicationSet and
  Agentgateway policy together.
- Hermes requests the stable `personal/default` capability. Agentgateway owns
  the provider/model choice so changing it does not require a Hermes
  reconfiguration. The initial mapping is MiniMax-M4. PLT-739 records a
  successful `text/strongest` request on 2026-12-05 using the existing Token
  Plan key, no PAYG fallback, and a shared quota window moving from 100% to 99%;
  exact billing attribution remains NOT_PROVEN. That evidence does not qualify
  the new Hermes to `personal/default` path, which still needs a real request.
- Hermes sends `OPENAI_API_KEY` only to its configured Agentgateway origin via
  the v0.23.6 custom OpenAI-compatible provider. Keys stay in the tenant ESO
  Secret; no key is in `config.yaml` or Git.
- Provider fallback is empty. A 429, budget block, or upstream quota error is
  surfaced to the user; no implicit PAYG or Factory model is selected.
- `personal/private` is a future explicitly local-only capability. Its route
  must fail closed if local inference is unavailable. The current agent does
  not classify message sensitivity or claim local-only processing.
- Inference policy is explicit by capability: `personal/default` allows the
  currently approved remote provider; future remote capabilities must name
  their approved providers; a local-only capability must have no remote route
  or fallback. Alias names and tenant identity alone do not classify data.
- The same policy applies to every model call, including embeddings, memory
  indexing, summaries, context compression, traces and auxiliary models. These
  paths must be disabled or routed through an explicitly approved capability
  until their provider, retention and logging behavior is qualified. They may
  not silently inherit a less restrictive remote default.
- Prompts and personal data are not added to metrics or access logs; usage is
  attributed by key, model alias and token counts.

## First tenant rollout boundary

The selected dependency is the maintained MIT chart
[`jyje/hermes-agent-helm`](https://github.com/jyje/hermes-agent-helm), pinned at
1.31.0 for Hermes v0.23.6. It uses the official image digest and the existing
Longhorn PVC; no chart fork or image rebuild is required. The alternative
`bjw-s-labs/helm-charts` app-template 5.3.0 can express the init containers,
mounts and raw resources, but its rendered Deployment selector contains an
immutable controller label absent from the existing Deployment. Kubernetes
server-side dry-run rejects an in-place apply with that selector, so migration
would require an extra delete/recreate phase. The former local chart was more
custom code and had review findings around init order and paths.

The chart renders a `Recreate` Deployment with one Hermes container running
`gateway run`, the official v0.23.6 image, UID/GID/fsGroup 10000, a read-only
root filesystem and dropped capabilities. It mounts the existing PVC at
`/opt/data/hermes-home` through the chart's `persistence.subPath: hermes-home`.
The chart's first init container mounts the PVC root and creates that owned
directory; the targeted migration init runs next, also against the root. Runtime
Hermes and the migration receive the same `HERMES_HOME`/`HOME` path required for
CLI and `kubectl exec`. This is the rendered contract; actual ownership,
environment and post-migration writes must be confirmed after rollout.

The migration reads the original PVC root, copies into a same-volume staging
directory, checks SQLite integrity, then atomically renames into the chart-created
destination. It retains source files and never removes the PVC. An interrupted
copy resumes only from its bounded marked staging path; unsafe symlinks and
unmarked non-empty destinations fail closed. Empty PVC, interruption/retry,
symlink and SQLite cases were tested locally. A Longhorn backup and isolated
restore/migration were previously proven; those drills are not repeated for this
chart review. The live PVC is not changed by Helm renders or server dry-runs.

The managed ConfigMap is mounted read-only at `/etc/hermes` and selected through
`HERMES_MANAGED_DIR`. The exact v0.23.6 runtime contract proved managed values
override conflicting persisted leaves while unrelated user values survive; it
also proved `dashboard.trusted_proxies` reaches the listener's proxy allowlist.
The generated pod template hashes both managed config and migration source so
GitOps changes restart the pod and converge only the platform-owned provider,
alias, gateway URL, API mode, model context, auth/trust and isolation fields.
User preferences, memory, sessions and integrations remain on the PVC.

### Webapp and Dashboard are distinct in Hermes v0.23.6

Hermes v0.23.6 documents both `hermes dashboard` and `hermes webapp`; its source
does not mark the Dashboard deprecated. The choice here is deliberate, not based
on a deprecation claim. The Dashboard is a separate management server on port
9119, with settings, API keys, metrics, sessions and an embedded TUI chat. Its
browser chat uses `/api/pty` and `/api/ws`. The selected Webapp is served by the
gateway on port 9120 and presents Desktop workspace features, including sessions
and profiles, messaging, artifacts, scheduled jobs, file tree, Git review,
previews and terminal rail. Their REST/WebSocket routes and frontend are not
drop-in compatible; any client using Dashboard-only paths must be retested or
removed explicitly.

The Webapp config is `webapp.enabled`, `webapp.host`, `webapp.port` and
`webapp.public_url`. The external origin is carried by `webapp.public_url` and
the callback is `<origin>/auth/callback`; `dashboard.public_url` only configures
the Dashboard. The Authentik public-client OIDC provider remains under
`dashboard.oauth.self_hosted` and its `dashboard.trusted_proxies` list is shared
by the Webapp listener. The Service, HTTPRoute and Cilium ingress must target
9120. This verifies the upstream configuration contract, not the live callback
or WebSocket session.

The Webapp and scheduler run within the same gateway process and home. That
reduces per-tenant processes and avoids a custom dashboard/scheduler sidecar.
The chart render and `helm lint` passed; server-side dry-run with the Argo
field-manager accepted the resources in the existing namespace. The exact
package downloaded from the Helm repository matched its separately pulled
release package byte-for-byte (SHA-256 `e361aca38168ae98860dcfee9b8777a9ff48d0bf7d8de5dd6e8443b27fb25bc8`).
The chart's TCP readiness probe checks port 9120 before the Service routes
requests; this proves listener availability only. These are STATIC/RECONCILED
checks, not a production rollout. Runtime gates remain: fresh Authentik callback, authenticated
Webapp chat, second exchange, PVC state after restart, memory, scheduler and
notifications.

The Hermes route is attached only to `Gateway/internal`; the route does not
authenticate a user by itself. Authentik must bind the application only to the
tenant's owner group and named breakglass administrators, and deny a synthetic
unrelated user. The previous callback failure (`Missing PKCE state cookie`) was
fixed by kube-ops#2486 and the trust contract was tested against the exact image;
the callback proof is only complete after a new browser session successfully
returns through Authentik. The trusted proxy address must remain limited to the
observed Cilium proxy and be rechecked after node restart.

Do not treat a rendered route, readiness probe or Webapp setting as proof of user
behavior. Earlier backup/restore and isolated migration references remain valid;
no live PVC migration or restore is performed as part of this chart comparison.

## Codex through Agentgateway qualification

- Observed versions for this mission: Agentgateway `v1.7.0`, Hermes `v0.23.6`,
  local Codex CLI `0.171.0-alpha.13.2`.
- The Agentgateway Codex client guide describes Codex CLI using
  `wire_api = "responses"` and a separate gateway bearer key. That proves
  client support for a gateway key, not ChatGPT subscription authentication;
  its documented test client is Codex CLI `0.144.4` and the current guide
  tracks Agentgateway `1.8`, not our deployed `1.7.0`.
- OpenAI's gateway instructions describe a different two-credential path:
  Codex signs in to ChatGPT, sends its user credential in `Authorization`,
  and separately authenticates to the gateway with native gateway OAuth or a
  scoped key in a cookie/custom header. For subscription inference, the gateway
  must forward the user's `Authorization` and optional `ChatGPT-Account-ID`
  unchanged to `chatgpt.com/backend-api/codex` `/models` and `/responses`.
  This is distinct from routing an OpenAI API key through the OpenAI API.
- The production `v1.7.0` model route documented here injects the Agentgateway
  provider credential (MiniMax Token Plan) and has no demonstrated policy or
  test for validating separate gateway OAuth and preserving each user's
  ChatGPT bearer and account identity to the Codex backend. Codex via this
  Agentgateway is therefore NOT_PROVEN; do not share OAuth tokens or claim
  subscription support. Keep the native per-user Codex provider as the
  temporary individual option if separately enabled.
- No custom OAuth proxy or broker is part of this delivery.

References:
[Agentgateway Codex client](https://agentgateway.dev/docs/standalone/latest/integrations/llm/clients/codex/),
[Codex gateway authentication and forwarding](https://learn.chatgpt.com/docs/enterprise/connect-to-a-gateway),
[Codex gateway compatibility](https://learn.chatgpt.com/docs/enterprise/gateway-compatibility).

## E2E acceptance

1. Two users sign in from GrapheneOS/Android and iPhone browser separately.
2. Direct URL guess, forged redirect and cross-tenant WebSocket/API access are
   denied; users cannot switch another person's profile.
3. A sends a draft Gmail request; no mail is sent until approval.
4. B asks to read A's data, and is refused by tools and credentials.
5. A receives a synthetic progressive 4-week workout + week menu + shopping
   list + calendar proposal, with zero writes.
6. B asks for an app; only an approved scoped Factory request is accepted.
7. Both agents preserve their own state across pod recycle and restore.
8. A third user can be admitted via the **single onboarding workflow** without
   touching Helm template, building an image, or editing per-user YAML.
9. Measure CPU/RAM/storage at 2 and 5 agents. Simulate 20–30 users; state
   supported concurrency honestly before adding permanent instances.

No user-facing capabilities are claimed live until the corresponding runtime
test is PASS.

<!-- vale on -->
