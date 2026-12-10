# Vikunja 2.8.0 native MCP

The deployment in `deployment.yaml` pins Vikunja `2.8.0`. Upstream provides a
native Streamable HTTP MCP endpoint at `/api/v2/mcp`; this lane adds no wrapper,
broker, client configuration, token, or runtime route.

## Proposed task tools

The synthetic contract at
[`tests/fixtures/vikunja-mcp-task-tools.json`](../../../../tests/fixtures/vikunja-mcp-task-tools.json)
uses only `https://vikunja.invalid/api/v2/mcp`. It describes a future bearer
token with `mcp:access`, `tasks:read_all`, `tasks:read_one`, `tasks:create`, and
`tasks:update`, and proposes `tasks_list`, `tasks_read`, `tasks_create`, and
`tasks_update` for a personal task workflow.

Vikunja 2.8.0 exposes a much larger MCP operation catalog. The upstream tool
exposure allow-list and API-token route permissions are separate controls; the
fixture's tool list does not prove that the server refuses other operations.
The upstream token permission `tasks:update` is route-wide and cannot limit
updates to due date, priority, or completion fields. `tasks:delete` and
sharing/team administration are not part of the proposed token permissions.

## Evidence and activation gate

`deployment.yaml` is static evidence of the image version only. The actual
endpoint availability, bearer identity, project membership, effective route
permissions, tool filtering, refusal, revocation, audit attribution, isolation,
and data sent to a model are **NOT_PROVEN**. SSO alone is not backend
authorization evidence.

Activation waits for PLT-769 and the shared PLT-796 recipe. Creating the bot,
granting its project access, and minting/delivering a token are reserved actions
tracked in PLT-362. No real bot, token, client, or service call was made for
this fixture tranche.

## Canonical sources

- [Vikunja MCP guide](https://vikunja.io/help/mcp/)
- [Vikunja API v2 guide](https://vikunja.io/docs/api-v2/)
- [v2.8.0 MCP exposure allow-list](https://github.com/go-vikunja/vikunja/blob/v2.8.0/pkg/modules/mcp/exposure.go)
- [v2.8.0 MCP connection settings](https://github.com/go-vikunja/vikunja/blob/v2.8.0/pkg/routes/api/v2/mcp.go)
