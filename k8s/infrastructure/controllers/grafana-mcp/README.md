# Grafana MCP

Read-only MCP server for the metrics, logs, alerts and dashboards of Grafana Cloud (`D-2026-12-23-05`). The MCP
gateway is its caller: route `plateforme-rakazo`, target `graf`.

## Security contract

- image pinned by digest;
- `--disable-write`: no write tool exists on the server;
- `--disable-api` and `--disable-rendering`: no path around the log filter;
- `--loki-enforced-matchers`: the server adds a namespace matcher to every LogQL query. Only platform
  namespaces are readable, never those of an application. A query that cannot be rewritten is refused;
- the MCP gateway bounds the dashboards, the contact points and the alert rows (`mcpGuardrails`);
- the streamable HTTP endpoint needs `MCP_GRAFANA_SERVER_TOKEN`;
- the Grafana credential is the existing Viewer token `GRAFANA_AGENT_READ_TOKEN`;
- no public HTTPRoute, no Kubernetes service-account token, egress to DNS and `smadja.grafana.net` only.

## Inbound token

The ExternalSecrets `grafana-mcp` and `mcp-gateway/mcp-gateway-grafana` compute the same hash from
`GRAFANA_AGENT_READ_TOKEN`. There is no other key to create. After a rotation, the two Secrets refresh within
one hour; until both have, the gateway receives 401 from this server and its other targets keep working.

## Checks after a deployment

1. The ExternalSecret is `Ready` and the pod is `Ready`.
2. From the route, `graf_list_datasources` answers.
3. `graf_query_loki_logs` on an application namespace returns no line.
