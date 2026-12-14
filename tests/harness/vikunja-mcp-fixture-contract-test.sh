#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fixture="$repo_root/tests/fixtures/vikunja-mcp-task-tools.json"
readme="$repo_root/k8s/applications/catalog/vikunja/README.md"
deployment="$repo_root/k8s/applications/catalog/vikunja/deployment.yaml"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

command -v jq >/dev/null || { echo "VIKUNJA_MCP_FIXTURE=FAIL: jq required" >&2; exit 1; }

jq -e '
  .fixtureOnly == true and
  .upstream.release == "v2.8.0" and
  .endpoint == "https://vikunja.invalid/api/v2/mcp" and
  .authentication.scheme == "bearer" and
  .authentication.token == null and
  .authentication.permissions == ["mcp:access", "tasks:read_all", "tasks:read_one", "tasks:create", "tasks:update"] and
  .allowTools == ["tasks_list", "tasks_read", "tasks_create", "tasks_update"] and
  ([.allowTools[], .denyExamples[]] | length == (unique | length)) and
  ([.denyExamples[]] | index("tasks_delete") != null and index("tasks_bulk_create") != null and index("tasks_bulk_update") != null and index("projects_delete") != null and index("project_teams_create") != null and index("task_comments_create") != null and index("task_attachments_delete") != null and index("teams_members_add") != null)
' "$fixture" >"$tmpdir/validated.json"

grep -Fq 'vikunja/vikunja:2.8.0@sha256:' "$deployment"
grep -Fq 'vikunja.invalid/api/v2/mcp' "$readme"
grep -Fq 'NOT_PROVEN' "$readme"
grep -Fq 'PLT-769' "$readme"
grep -Fq 'PLT-796' "$readme"
grep -Fq 'PLT-362' "$readme"
grep -Fq 'BOT_SECRET_CONTRACT (R2, inactive)' "$readme"
grep -Fq 'bot-talos-vikunja-bot' "$readme"
grep -Fq 'APP_VIKUNJA_BOT_TALOS_TOKEN' "$readme"
grep -Fq 'vikunja-mcp-bot' "$readme"
grep -Fq 'VIKUNJA_MCP_TOKEN' "$readme"
grep -Fq 'Expiry, rotation' "$readme"

if grep -Fq 'tasks.smadja.dev' "$fixture" || grep -Eiq 'token["[:space:]]*:["[:space:]]*[A-Za-z0-9._~-]{12,}' "$fixture"; then
  echo "VIKUNJA_MCP_FIXTURE=FAIL: live endpoint or token-like value in fixture" >&2
  exit 1
fi

echo "VIKUNJA_MCP_FIXTURE=PASS (STATIC_FIXTURE_ONLY; EFFECTIVE_AUTH_NOT_PROVEN)"
