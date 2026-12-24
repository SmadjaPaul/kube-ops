# Argo CD MCP operator contract

This deployment is the read-only machine interface to Argo CD for SRE agents.

## Security

- `mcp-for-argocd` is pinned to v0.9.0 or newer because v0.8.0 is affected by GHSA-rp45-5x3v-48mr.
- `MCP_READ_ONLY=true` removes application mutation, sync and resource-action tools.
- `ARGOCD_API_TOKEN` authenticates the MCP server outbound to Argo CD.
- `MCP_AUTH_TOKEN` is a distinct inbound bearer token for callers.
- The Argo account `argocd-mcp` maps only to `role:readonly`.
- CiliumNetworkPolicy `argocd-mcp` is a second boundary: ingress on 3000 only from the `mcp-gateway` pods and the nodes (entities `host`/`remote-node`). No Gateway reaches it.
- Egress is DNS and `argocd-server` only (PLT-645): `agent-observers` does not inherit `clusterwide-dns-kubeapi`, so no LAN, Kubernetes API, internal Gateway or Internet. A new pod in this namespace needs its own egress policy.

## Activation

Active since 2026-11-19 (`replicas: 1`, `externalsecret.yaml` rendered).

- Argo token: `argocd account generate-token --core --account argocd-mcp` piped into `scripts/doppler-safe.sh set ARGOCD_MCP_API_TOKEN -p cluster -c prd`.
- Inbound token: random, Doppler `cluster/prd` `ARGOCD_MCP_AUTH_TOKEN`.
- Local operator access (Claude Code): `claude mcp add -s local argocd -- bash <repo>/scripts/argocd-mcp-stdio.sh`. The script opens `kubectl port-forward` 127.0.0.1:13030 → `svc/argocd-mcp:3000` when needed and runs `scripts/lib/mcp-http-bridge.py` (stdio ↔ HTTP) under `doppler-safe.sh run --only ARGOCD_MCP_AUTH_TOKEN`; the token stays in the bridge environment. A `headersHelper` cannot work: doppler-mask replaces the token in stdout.
- Proof 2026-11-19: 11 tools exposed, all read-only; `list_applications` PASS; `sync_application` → `Tool ... not found`.
- Rotation: generate a new token, `set` it in Doppler, let the ExternalSecret refresh (Reloader restarts the pod), then revoke the old token id with `argocd account delete-token`.

## External access

There is no public endpoint. The route `argocd-mcp.smadja.dev` (PLT-401) is removed: a static bearer was its only protection.

- External clients use the Cloudflare MCP portal `https://mcp-cloud.smadja.dev/mcp`: Cloudflare Access (Authentik login, MFA, one identity), then `mcp-gateway`, then this server. See `docs/operations/mcp-claude-cloud.md`.
- The portal exposes two Argo CD tools: `list_applications` and `get_application`. The nine other read tools stay available to the in-cluster routes that allow them and to the port-forward above.
- Authentication does not change: every request carries the inbound bearer, and `MCP_READ_ONLY=true` stays.
- Proof after merge (no value printed): `POST https://argocd-mcp.smadja.dev/mcp` answers 404 from outside; `list_applications` through the portal returns applications.
- Rotation of the inbound bearer: new random value in Doppler `cluster/prd` `ARGOCD_MCP_AUTH_TOKEN` (`scripts/doppler-safe.sh set`), ExternalSecret refresh (Reloader restarts the pod). `mcp-gateway` reads the same key. There is no overlap window.
- Rollback: revert the pull request that removed the route.

No token value belongs in Git or diagnostic output.
