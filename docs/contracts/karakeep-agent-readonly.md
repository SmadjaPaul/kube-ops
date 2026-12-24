# Karakeep agent read-only contract (fixture)

**Status:** STATIC fixture only. The route used by the personal agent has its own file, `k8s/applications/platform/mcp-gateway/karakeep-openapi.json` (`docs/operations/rakazo-plt-985.md`).

The reduced OpenAPI document in this directory is derived from Karakeep `v0.32.0`. The version pinned in `k8s/applications/ai/karakeep/web-statefulset.yaml` is now `0.36.0`; the fixture has not been re-checked against it. Its operations are `GET /bookmarks/search`, `GET /lists`, and `GET /lists/{listId}`. The fixture omits the `includeContent` query parameter and uses the reserved `.invalid` host so it cannot address a live service accidentally. Bookmark search uses a metadata-only `BookmarkSummary` projection. Both list operations use a closed, metadata-only `List` projection that excludes user-authored `description` and smart-list `query` fields. These schemas describe a future redacted response, not the raw Karakeep wire shape. The raw detail operation `GET /bookmarks/{bookmarkId}` is excluded because its `Bookmark` response can include link HTML, asset text, and archive references.

No create, update, delete, upload, admin, feed, or crawl operation is admitted. This keeps the fixture away from the server-side URL fetch that makes creating a URL bookmark an SSRF boundary. Miniflux's existing save-to-Karakeep path remains a separate user action and is not changed here.

The upstream v0.32.0 `Bookmark` response includes a `content` union: link responses can carry `htmlContent` and archive asset references, while asset responses can carry text in `content`. `includeContent` defaults to `false` for search, but that does not constrain the detail route and does not prove which fields a deployed service returns. The fixture therefore removes the detail route and defines a metadata-only redacted projection without `content`, `assets`, `note`, or `summary`. Its `List` projection also omits `description` and `query`, which can contain private text and user-defined smart-list criteria. These are target contracts for a response filter; no such filter is configured or proven, and the fixture is not the raw Karakeep wire schema. Do not connect it to a live service or send bookmark or list data to a model until exact response filtering, PLT-769 tenant isolation, and the disclosure boundary are proven. Even projected titles, tags, and list names remain private and untrusted. This fixture contains no personal records.

## Authorization boundary

Karakeep `v0.32.0` defines per-resource API-key scopes, including `bookmarks:read` and `lists:read`. Static inspection of the same tag shows the REST routers use `authMiddleware`; the `apiKeyScopeMiddleware` is only attached to the single-file bookmark route in `packages/api/routes/bookmarks.ts`, and is not attached to the read routes above or the list router. Therefore this fixture does **not** prove backend scope enforcement. Until the exact deployed contract and Agentgateway refusal behavior are proven, no API key or live route may be used. The field `x-authorization-status: NOT_PROVEN` is intentional.

The bearer scheme in this fixture documents the protocol shape only. It does not contain a key, server credential, tenant claim, or authorization grant.

## Canonical sources

- [Karakeep v0.32.0 OpenAPI source](https://github.com/karakeep-app/karakeep/blob/v0.32.0/packages/open-api/karakeep-openapi-spec.json)
- [Karakeep v0.32.0 API-key scope middleware](https://github.com/karakeep-app/karakeep/blob/v0.32.0/packages/api/middlewares/apiKeyScopes.ts)
- [Karakeep v0.32.0 bookmark REST routes](https://github.com/karakeep-app/karakeep/blob/v0.32.0/packages/api/routes/bookmarks.ts)
- [Karakeep v0.32.0 content option defaults](https://github.com/karakeep-app/karakeep/blob/v0.32.0/packages/api/utils/types.ts)
- [Karakeep v0.32.0 list REST routes](https://github.com/karakeep-app/karakeep/blob/v0.32.0/packages/api/routes/lists.ts)
- [Karakeep v0.32.0 API-key scopes](https://github.com/karakeep-app/karakeep/blob/v0.32.0/packages/shared/types/apiKeys.ts)

## Gates before runtime admission

- PLT-769: exact-head Agentgateway identity, operation allowlist, refusal, revocation, and tenant-isolation proof.
- PLT-796: shared recipe proving the effective identity and backend refusal for this connector.
- Confirm the deployed Karakeep version still matches the fixture and resolve whether its API-key scopes are effective on the selected REST routes.
- Keep `create-bookmark` disabled until server-side egress/SSRF controls and URL validation are demonstrated. No production key, service call, or private content is part of this fixture.
