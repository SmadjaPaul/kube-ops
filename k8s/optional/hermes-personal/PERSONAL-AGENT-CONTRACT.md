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
  budget and usage identity. Factory credentials and model defaults are not
  reused.
- Hermes requests the stable `personal/default` capability. Agentgateway owns
  the provider/model choice so changing it does not require a Hermes
  reconfiguration. The initial mapping is MiniMax-M4 and remains unusable until
  subscription rights and the runtime protocol are proven.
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

- The Hermes route is attached only to `Gateway/internal`; the initial tenant
  is not published through the public listener.
- The route does not itself authenticate users. Hermes' Authentik OIDC client
  and its application group bindings must deny an unrelated identity and allow
  only the tenant owner (plus named breakglass administrators) before the
  tenant is declared usable.
- Persistence, dashboard access, scheduler recovery, real M4 inference,
  long-context compression, tool calling and quota enforcement are reported
  separately as runtime evidence; rendered Kubernetes resources are not proof
  that those user paths work.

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
