# Hermes Engineering — staged chart values (PLT-746)

**NOT ADMITTED.** No Kustomization, Application or ApplicationSet references this directory. Do not apply it directly. The existing personal tenant is unchanged. The owner decision is homelab-infra#976 (D-2026-12-11-01). No runtime proof.

Reuse jyje/hermes-agent-helm 1.31.0 and the pinned official Hermes image from Personal. Separate namespace `hermes-engineering`, release `hermes`, PVC and ServiceAccount; no ServiceAccount token, root filesystem read-only, no terminal/code/browser, no migration of personal home. The new `engineering/default` alias and `hermes-engineering-runtime` Secret are prerequisites, not existing resources. No notification credentials are inherited. No HTTPRoute is emitted: authentication must be qualified first. The Engineering MCP client references #2625; it is not operational until that route, its key and OAuth are qualified. The dedicated ESO reference uses #2626. No route is enabled.

## Offline checks (no deployment)

```sh
python3 -m unittest discover -s k8s/optional/hermes-engineering -p 'test_*.py'
python3 k8s/optional/hermes-engineering/render_application.py > /tmp/hermes-engineering-application.yaml
helm template hermes hermes-agent --repo https://jyje.github.io/hermes-agent-helm --version 1.31.0 --namespace hermes-engineering -f k8s/optional/hermes-engineering/values.json > /tmp/hermes-engineering-render.yaml
```

Check rendered Service/Deployment selectors, PVC preparation, mount ownership, config checksum/reload, namespace isolation and Cilium policy against the exact image. The proxy address is inherited from Personal and must be revalidated for Engineering; model context and alias are pending provider qualification.

## Admission gates (separate reviewed PRs)

Dependencies: #2626 (inference), #2627 (identity/project/network), #2625 (MCP route). The generated Application must be reviewed separately and initially has manual sync, no HTTPRoute and no automated prune. Never sync before the named dependencies are reconciled. The namespace must be excluded from the clusterwide LAN/API policy.

1. Owner merges decision; dedicated Authentik public PKCE client, application and Paul-only binding. Prove denial of unrelated user before internal HTTPRoute. No family group or public tunnel.
2. Dedicated Agentgateway alias/key/budget, no PAYG/fallback; use ESO secret reference, never a shared personal key. Validate Cilium DNS/egress, render and server dry-run; separate AppProject/namespace with restricted PSA, explicit destinations/resources and no cluster API credential. Use the renderer below to add config checksum from managed ConfigMap. Keep rollout disabled until reviewed.
3. GitHub/Linear/Optio MCP via existing MCP gateway, separate Engineering route/identity. Start read-only; narrowly scoped writes after positive and negative tests; admission/idempotence server-side. No administrative GitHub token or merge app key at Hermes; no raw Optio admin API in prompt context.
4. Reuse watcher and scheduler; qualify native event/cron features on pinned version. Bounded wake-up/dedupe; no second dispatcher. Two real independent workers after credential/breaker and admission are resolved. Terminal stays disabled until separate workspace backend and denial tests are proven.
5. Actual login, tools/list and tools/call, persistence/restart, worker PR, independent review, merge via allowed path and runtime/Linear reconciliation. No claim these values implement those capabilities.

Rollback: no active resources in this PR. For later admission suspend wake-ups/requests, revoke only Engineering credentials and remove route after checking independent recovery; preserve PVC and personal service. Do not broaden docs-only merge mandate before rollback qualification.
