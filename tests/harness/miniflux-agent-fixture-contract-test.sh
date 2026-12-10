#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fixture="$repo_root/docs/contracts/miniflux-agent-readonly-2.3.6.json"
contract="$repo_root/docs/contracts/miniflux-agent-readonly-2.3.6.md"
deployment="$repo_root/k8s/applications/catalog/miniflux/deployment.yaml"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

command -v jq >/dev/null || { echo "MINIFLUX_AGENT_FIXTURE=FAIL: jq required" >&2; exit 1; }

jq -e '
  .openapi == "3.0.0" and
  .info.version == "2.3.6" and
  .servers == [{"url":"https://miniflux.invalid/v1"}] and
  .security == [{"apiKey":[]}] and
  .components.securitySchemes.apiKey.name == "X-Auth-Token" and
  .["x-fixture-only"] == true and
  .["x-authorization-status"] == "NOT_PROVEN" and
  ([.paths | keys[]] | sort) == ["/entries", "/entries/ids"] and
  (.paths["/entries/ids"] | keys) == ["get"] and
  (.paths["/entries"] | keys) == ["put"] and
  (.paths["/entries/ids"].get.operationId == "listUnreadEntryIds") and
  ([.paths["/entries/ids"].get.parameters[] | select(.name == "status")] | length == 1 and .[0].in == "query" and .[0].required == true and .[0].schema.enum == ["unread"]) and
  ([.paths["/entries/ids"].get.parameters[] | select(.name == "limit")] | length == 1 and .[0].required == false and .[0].schema.type == "integer" and .[0].schema.minimum == 1 and .[0].schema.maximum == 100 and .[0].schema.default >= 1 and .[0].schema.default <= 100) and
  ([.paths["/entries/ids"].get.parameters[] | select(.name == "offset")] | length == 1 and .[0].in == "query" and .[0].required == false and .[0].schema.type == "integer" and .[0].schema.minimum == 0 and .[0].schema.default == 0) and
  (.paths["/entries/ids"].get.responses["200"].content["application/json"].schema["$ref"] == "#/components/schemas/EntryIDsResult") and
  (.paths["/entries"].put.operationId == "markSelectedEntriesRead") and
  (.paths["/entries"].put.requestBody.required == true) and
  (.paths["/entries"].put.requestBody.content["application/json"].schema["$ref"] == "#/components/schemas/MarkReadRequest") and
  (.components.schemas.EntryIDsResult.required | sort) == ["entry_ids", "total"] and
  (.components.schemas.EntryIDsResult.properties | keys | sort) == ["entry_ids", "total"] and
  (.components.schemas.EntryIDsResult.properties.entry_ids.type == "array") and
  (.components.schemas.EntryIDsResult.properties.entry_ids.items == {"type":"integer","format":"int64"}) and
  (.components.schemas.EntryIDsResult.properties.total == {"type":"integer","minimum":0}) and
  (.components.schemas.EntryIDsResult.additionalProperties == false) and
  (.components.schemas.MarkReadRequest.properties | keys | sort) == ["entry_ids", "status"] and
  (.components.schemas.MarkReadRequest.required | sort) == ["entry_ids", "status"] and
  (.components.schemas.MarkReadRequest.properties.entry_ids.type == "array" and .components.schemas.MarkReadRequest.properties.entry_ids.items == {"type":"integer","format":"int64"} and .components.schemas.MarkReadRequest.properties.entry_ids.minItems == 1 and .components.schemas.MarkReadRequest.properties.entry_ids.maxItems == 100) and
  .components.schemas.MarkReadRequest.properties.status == {"type":"string","enum":["read"]} and
  .components.schemas.MarkReadRequest.additionalProperties == false and
  ([.["x-excluded-operations"][] | select(test("entries/\\{entryID\\}.*(fetch-content|save)|api-keys|administration"))] | length) >= 5
' "$fixture" >"$tmpdir/validated.json"

grep -Fq 'ghcr.io/miniflux/miniflux:2.3.6@sha256:' "$deployment"
grep -Fq 'no per-operation scope' "$contract"
grep -Fq 'NOT_PROVEN' "$contract"
grep -Fq 'mark_read: false' "$contract"
if grep -Fq 'rss.smadja.dev' "$fixture" || grep -Eiq '"(apiKey|token)"[[:space:]]*:[[:space:]]*"[A-Za-z0-9._~-]{12,}' "$fixture"; then
  echo "MINIFLUX_AGENT_FIXTURE=FAIL: live endpoint or token-like value in fixture" >&2
  exit 1
fi

echo "MINIFLUX_AGENT_FIXTURE=PASS (STATIC_FIXTURE_ONLY; CONTENT_READ_AND_EFFECTIVE_AUTH_NOT_PROVEN)"
