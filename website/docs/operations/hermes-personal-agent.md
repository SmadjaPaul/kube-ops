---
sidebar_position: 20
title: Hermes personal agent deployment contract
description: Personal Hermes inference, identity, persistence, privacy and rollout gates
---

<!-- vale off -->

# Personal agent experience & authority contract — PLT-157/159/160/161

This is the **per-user product behavior**, not merely infrastructure.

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
  user subject ↔ allowed OIDC application/agent**; the webapp/dashboard identity
  is an administrator **of that one instance**.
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

- The chart configuration uses the restricted non-root policy with the image's built-in
  Hermes UID/GID 10000. Its upstream entrypoint dispatcher runs as a child of a
  signal-forwarding shell, so Kubernetes takes the non-PID-1 bootstrap path
  instead of starting s6. Kubernetes supervises the dashboard and gateway
  containers; s6 service supervision is unavailable in this mode. The shared
  PVC uses `fsGroup: 10000`; the volume root can remain owned by root, which
  Hermes v0.23.6 rejects as an unsafe control path. The chart's supported
  `persistence.mountPath` is set to `/opt/data/hermes-home`, so the chart
  supplies `HERMES_HOME` and `HOME` directly without duplicate environment
  names. This matters because the tenant Application uses ServerSideApply.

  Chart bootstrap is disabled for this path. A first, non-root init container
  copies the chart's default `config.yaml` and `SOUL.md` into the PVC root only
  when those files do not already exist. The following migration init container
  copies the old home into the configured subdirectory on the same PVC,
  creates its `home` directory, checks available space and SQLite files, then
  atomically renames the stage. It never removes the original data. Relative
  symlinks confined to the source are preserved; absolute or escaping links
  fail closed. An interrupted, UID-10000-owned staging directory is removed at
  that exact bounded path and recopied from the untouched source. Other
  unmarked destinations fail closed. After Hermes writes to the new home, the
  retained source stops receiving updates; recovery must preserve the newer
  target state and never repoint Hermes to the stale source. Keep the existing
  backup and source copy until recovery from the new home is verified.

- These are the declared chart effects. The tenant unittest suite covers empty
  PVC initialization, source preservation, interrupted-copy recovery, symlink
  handling and SQLite integrity. A render of the pinned chart produced unique
  environment names, and a server-side dry run with the Argo field manager
  accepted the Deployment. Neither check proves the live tenant migration or
  chat path; those remain runtime gates after merge and Argo reconciliation.
  The read-only Hermes managed scope remains mounted at `/etc/hermes` and set
  through `HERMES_MANAGED_DIR` in both containers. It overlays only the platform-owned
  model alias, provider, gateway URL, key environment-variable name, context,
  API mode and empty fallback list. User configuration remains on the PVC and
  is merged at load time, so GitOps can converge these fields without replacing
  preferences, memory or integrations.

- The Hermes route is attached only to `Gateway/internal`; the initial tenant
  is not published through the public listener.
- The route does not itself authenticate users. Hermes' Authentik OIDC client
  and its application group bindings must deny an unrelated identity and allow
  only the tenant owner (plus named breakglass administrators) before the
  tenant is declared usable.
- Hermes v0.23.6 reads `/etc/hermes/config.yaml` when `HERMES_MANAGED_DIR=/etc/hermes`
  and merges managed values over the persisted user config by leaf; managed values
  win while unrelated user preferences survive. Its dashboard listener derives
  Uvicorn's `forwarded_allow_ips` from the effective `dashboard.trusted_proxies`.
  These behaviors are covered by Hermes' v0.23.6 source and an isolated contract
  run using the exact pinned image digest. The run proved a synthetic managed
  alias and proxy address override conflicting persisted values, that the proxy
  allowlist reaches Uvicorn, and that `X-Forwarded-Proto: https` is honored from
  the configured peer but ignored from an untrusted peer. It did not exercise the
  deployed tenant or an Authentik callback. The reusable probe is
  `k8s/optional/hermes-personal/managed_config_runtime_contract.py`; run it only
  inside the pinned image with an empty synthetic `HERMES_HOME`, the managed
  ConfigMap mounted read-only at `/etc/hermes`, and
  `HERMES_EXPECTED_TRUSTED_PROXY` set. Its source contracts are Hermes v0.23.6's
  [managed scope](https://github.com/NousResearch/hermes-agent/blob/v0.23.6/hermes_cli/managed_scope.py),
  [config merge](https://github.com/NousResearch/hermes-agent/blob/v0.23.6/hermes_cli/config.py),
  and [dashboard listener](https://github.com/NousResearch/hermes-agent/blob/v0.23.6/hermes_cli/web_server_lifecycle.py).
- The pre-fix tenant runtime returned `hermes_session_pkce` with `SameSite=Lax`
  and without `Secure`; the real Authentik callback then reported the PKCE state
  cookie missing. Hubble observed the Cilium gateway request originating from a
  node address. PR #2486 proposes to trust that single observed address in the
  read-only managed overlay remains enabled. The chart bootstrap init is disabled
  for the configured subdirectory path; defaults are seeded without overwriting
  existing PVC files before migration.
  Cookie attributes and the synthetic image contract do not prove the deployed
  callback works: a fresh-session Authentik login and chat are still required
  after the PR is merged and reconciled. The proxy address must also be checked
  again after a node restart before treating that trust entry as stable.
- Persistence, dashboard access, scheduler recovery, real M4 inference,
  long-context compression, tool calling and quota enforcement are reported
  separately as runtime evidence; rendered Kubernetes resources are not proof
  that those user paths work.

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
