#!/usr/bin/env bash
# PLT-801: inert Karakeep OpenAPI fixture stays read-only and cannot target a live host.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

spec=docs/contracts/karakeep-agent-readonly-openapi-0.32.0.json
fail() { echo "FAIL: $*" >&2; exit 1; }
command -v jq >/dev/null || fail "missing jq"
[[ -s "$spec" ]] || fail "fixture missing: $spec"
for list in scripts/check-bash-tests.list scripts/check-bash-tests-ci.list; do
  grep -Fxq 'tests/harness/karakeep-agent-openapi-fixture-test.sh' "$list" || fail "test missing from $list"
done
jq -e '
  .openapi == "3.0.0" and
  .info.version == "0.32.0" and
  .servers == [{"url":"https://karakeep.invalid/api/v1"}] and
  .["x-lifecycle"] == "fixture-only; not wired to a runtime gateway" and
  .["x-authorization-status"] == "NOT_PROVEN" and
  .components.securitySchemes.bearerAuth.type == "http" and
  .components.securitySchemes.bearerAuth.scheme == "bearer"
' "$spec" >/dev/null || fail "fixture provenance, inert host, or authorization marker changed"

expected=$(printf '%s\n' \
  'GET /bookmarks/search' \
  'GET /lists' \
  'GET /lists/{listId}' | sort)
actual=$(jq -r '.paths | to_entries[] | .key as $path | .value | keys[] | "\(ascii_upcase) \($path)"' "$spec" | sort)
[[ "$actual" == "$expected" ]] || fail "operation allowlist changed: $actual"

jq -e '
  [.paths[][]] as $ops |
  all(.paths[]; keys == ["get"]) and
  all($ops[]; .security == [{"bearerAuth":[]}]) and
  all($ops[]; all((.parameters // [])[]; .name != "includeContent")) and
  all($ops[]; has("requestBody") | not)
' "$spec" >/dev/null || fail "fixture admits a write, includeContent parameter, or unauthenticated operation"

jq -e '
  (.paths | has("/bookmarks/{bookmarkId}") | not) and
  (.components.schemas.PaginatedBookmarks.properties.bookmarks.items["$ref"] == "#/components/schemas/BookmarkSummary") and
  (.components.schemas.BookmarkSummary.additionalProperties == false) and
  ((.components.schemas.BookmarkSummary.properties | keys | sort) == ["archived", "createdAt", "favourited", "id", "modifiedAt", "tags", "title"]) and
  (.paths["/lists"].get.responses["200"].content["application/json"].schema.properties.lists.items["$ref"] == "#/components/schemas/List") and
  (.paths["/lists/{listId}"].get.responses["200"].content["application/json"].schema["$ref"] == "#/components/schemas/List") and
  (.components.schemas.List.additionalProperties == false) and
  ((.components.schemas.List.properties | keys | sort) == ["hasCollaborators", "icon", "id", "name", "parentId", "public", "type", "userRole"]) and
  ([.components.schemas.BookmarkSummary | paths(scalars) as $p | $p[-1] as $key | select(["content", "htmlContent", "assets", "note", "summary", "contentAssetId", "fullPageArchiveAssetId", "precrawledArchiveAssetId"] | index($key))] | length == 0)
' "$spec" >/dev/null || fail "bookmark/list projection exposes a field outside its reduced allowlist"
grep -Fq 'excludes user-authored `description` and smart-list `query`' docs/contracts/karakeep-agent-readonly.md ||
  fail "the redacted list projection is not documented"
grep -Fq 'metadata-only redacted projection' docs/contracts/karakeep-agent-readonly.md ||
  fail "the metadata-only target projection is not documented"
grep -Fq 'no such filter is configured or proven' docs/contracts/karakeep-agent-readonly.md ||
  fail "the missing runtime response filter is not documented"
grep -Fq 'defaults to `false`' docs/contracts/karakeep-agent-readonly.md ||
  fail "upstream includeContent default is not recorded"

echo 'KARAKEEP_AGENT_OPENAPI_FIXTURE=PASS'
