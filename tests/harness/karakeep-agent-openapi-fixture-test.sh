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
  'GET /bookmarks/{bookmarkId}' \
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
  any(.components.schemas.Bookmark.properties.content.oneOf[];
    .properties.content.type == "string" and .properties.content.nullable == true) and
  any(.components.schemas.Bookmark.properties.content.oneOf[];
    .properties.htmlContent.type == "string" and .properties.htmlContent.nullable == true)
' \
  "$spec" >/dev/null || fail "bookmark detail content field changed; requalify disclosure wording"
grep -Fq 'Search and detail both reference the `Bookmark` response schema' docs/contracts/karakeep-agent-readonly.md ||
  fail "search and detail schema sharing is not explicit in the contract"
grep -Fq 'defaults to `false`' docs/contracts/karakeep-agent-readonly.md ||
  fail "upstream includeContent default is not recorded"

echo 'KARAKEEP_AGENT_OPENAPI_FIXTURE=PASS'
