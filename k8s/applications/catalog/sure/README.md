# Sure

Deployed by the catalog root. Routes: `budget.smadja.dev`, and `sure.smadja.dev` (API and MCP, pages redirect), Gateways `external` and `internal`.

Accounts:

- Sign-in goes through Authentik (`family` and `authentik-admins`). Local password
  login is disabled. The first OIDC sign-in creates a separate Sure household.
- The local signup form is closed (`ONBOARDING_STATE=closed`): `/registration/new`
  redirects to the sign-in page. OIDC account creation does not use this setting.
  A household invitation link also lands there: the invited person signs in with
  Authentik, which accepts the pending invitation for the same e-mail.
  A value saved in Settings > Self-hosting overrides the variable: keep it closed.

Design notes:

- OIDC JIT creation is enabled; Authentik is the authorization boundary.
- One web pod + one worker pod + one ephemeral Valkey pod + one CNPG instance.
- The 5Gi `/rails/storage` PVC is RWO and intentionally V1/single-node scoped.
- PostgreSQL WAL/base backup uses the R2 CNPG pattern (`sure-r2-store`, PLT-94/PLT-245).
- Sure's built-in AI is not enabled. Its MCP server (`POST /mcp`, PLT-985) serves the MCP gateway,
  route `paul-agent`: read only, by the gateway's tool list. Keys: `APP_SURE_MCP_API_TOKEN` and
  `APP_SURE_MCP_USER_EMAIL`. See `docs/operations/rakazo-plt-985.md`.
