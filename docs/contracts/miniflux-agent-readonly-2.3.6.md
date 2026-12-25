# Miniflux 2.3.6 agent contract (fixture only)

**Status:** STATIC fixture only. No Miniflux key, gateway route, service call, or runtime client is included.

The MCP gateway route of the personal agent is separate from this fixture and wider: see
[`rakazo-plt-985.md`](../operations/rakazo-plt-985.md), « Mealie et Miniflux ».

The deployed image in [`k8s/applications/catalog/miniflux/deployment.yaml`](../../k8s/applications/catalog/miniflux/deployment.yaml) is pinned to 2.3.6. The reduced contract in [`miniflux-agent-readonly-2.3.6.json`](miniflux-agent-readonly-2.3.6.json) targets only the versioned API source from tag `2.3.6`, and uses `https://miniflux.invalid/v1` so the fixture cannot address the live service.

## Narrow operation set

- `GET /entries/ids?status=unread` returns IDs and a total only. It does not expose article text, URLs, feed metadata, enclosures, or user information to the model.
- `PUT /entries` accepts only a nonempty selected ID list and `status: read`. The fixture does not admit `starred`, `unread`, bulk mark-all, feed management, or user/API-key administration.
- The article text remains available in the Miniflux user interface. This fixture intentionally does not implement an agent content-reading flow because feed entries and URLs may contain credentials or other sensitive material.
- Marking read is a separate, explicit user action. The existing knowledge contract keeps `mark_read: false` for Miniflux → Karakeep capture and requires a saved entry to remain unread ([`connaissances-v1.md`](connaissances-v1.md)).

## Authorization and disclosure limits

Miniflux documents per-application API keys sent in `X-Auth-Token`; the v2.3.6 API registers a broad set of feed, entry, category, user, and API-key routes behind API-key authentication. The API key has no per-operation scope in this contract. The associated account and endpoint authorization still matter, but the fixture does not prove which identity Hermes would present, whether the gateway enforces this allowlist, whether a denied operation is refused and logged, or whether the deployed backend applies user isolation. All of those are **NOT_PROVEN**.

The synthetic contract is not permission evidence. No API key is created or copied. Runtime admission requires PLT-769's gateway identity/refusal/audit proof, PLT-796's shared recipe, and the reserved PLT-362 key gesture. Do not widen the user role or send raw feed content to a model to make this fixture look functional.

## Canonical sources

- [Miniflux API authentication and endpoint guide](https://miniflux.app/docs/api.html)
- [Miniflux v2.3.6 release notes](https://github.com/miniflux/v2/releases/tag/2.3.6)
- [v2.3.6 route registrations](https://github.com/miniflux/v2/blob/2.3.6/internal/api/api.go)
- [v2.3.6 entry handlers](https://github.com/miniflux/v2/blob/2.3.6/internal/api/entry_handlers.go)
- [v2.3.6 entry request models](https://github.com/miniflux/v2/blob/2.3.6/internal/model/entry.go)
- [v2.3.6 entry validation](https://github.com/miniflux/v2/blob/2.3.6/internal/validator/entry.go)
- [v2.3.6 API-key authentication middleware](https://github.com/miniflux/v2/blob/2.3.6/internal/api/middleware.go)
