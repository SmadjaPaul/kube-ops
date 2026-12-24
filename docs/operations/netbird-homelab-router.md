# NetBird homelab routing peer (PLT-843)

The manifests live in `k8s/clusters/homelab/netbird-router/`. The homelab `infrastructure` ApplicationSet generates the Argo Application `infra-netbird-router` from this path. The Deployment is in sync wave 1, so the CiliumNetworkPolicy (wave 0) exists before the first router Pod.

The setup key `NETBIRD_SETUP_KEY_HOMELAB_ROUTER` comes from the homelab-infra ARC apply (`infrastructure/prd`) and is promoted to `cluster/prd`, which the `doppler-cluster` store reads. The value stays in Doppler: never copy it into Git, logs or a terminal. To promote a new key from the kube-ops checkout, with shell tracing disabled:

```bash
bash scripts/doppler-safe.sh run --only NETBIRD_SETUP_KEY_HOMELAB_ROUTER -p infrastructure -c prd -- sh -c 'printf %s "$NETBIRD_SETUP_KEY_HOMELAB_ROUTER" | bash scripts/doppler-safe.sh set NETBIRD_SETUP_KEY_HOMELAB_ROUTER -p cluster -c prd'
bash scripts/doppler-safe.sh has NETBIRD_SETUP_KEY_HOMELAB_ROUTER -p cluster -c prd
```

The first sync enrolls one peer in the `Homelab Routers` NetBird group. Its identity is stored in `/var/lib/netbird-router` on `homeops-01`; the Deployment pins to that single Talos node. The setup key is one-off and expires after seven days; it is not needed after enrollment. If it expires before the first enrollment, a new key is required. Replacing or reprovisioning the node requires a new key and a deliberate re-enrollment plan.

A Ready Pod does not prove a connection (no probe). Check the peer from homelab-infra with `just kubectl -n netbird exec deploy/netbird-router -- netbird status`.

## Stop or roll back

The ApplicationSet uses `preserveResourcesOnDeletion: true`: reverting the path entry removes the Application but leaves the router running. To stop the peer, set `replicas: 0` in `deployment.yaml` through a PR and let Argo sync. Retiring the router for good is a separate reviewed PR: it removes the ApplicationSet entry, the `scripts/plan/roots.txt` line and the contract test requirement, and then needs the leftover namespace resources cleaned up. Keep the node state and the NetBird peer until recovery needs are reviewed. A client can leave the path at once with `netbird down`.

Admission review: the namespace explicitly uses the `privileged` Pod Security level required because `baseline` and `restricted` both refuse the added `NET_ADMIN` capability; the container is not `privileged: true`, has no host network, and disables privilege escalation. The image runs rootful with `NET_ADMIN` only. NetBird documents `SYS_ADMIN` and `SYS_RESOURCE` for its eBPF mode; they are not granted, and routing works without them (RUNTIME, 14/12, PLT-843); a narrow Semgrep exception documents that requirement. Its root filesystem is read-only, state is on the declared hostPath, runtime socket is on memory `emptyDir`, and logs go to stdout. The hostPath baseline check is audit-only; the existing OKE router uses the same hostPath pattern.

The router CiliumNetworkPolicy allows DNS through CoreDNS, NetBird Cloud control/STUN/relay traffic on the documented client ports, and only these private destination and port pairs:

| Endpoint | Allowed ports |
| --- | --- |
| UniFi `10.0.20.1` | TCP 443, TCP/UDP 53 |
| Proxmox `10.0.20.51` | TCP 8006 |
| Talos/Kubernetes API `10.0.20.60` (entity `host`) | TCP 6443, TCP 50000 |
| Internal Gateway `10.0.20.192` | TCP 443 |
| Home Assistant, Gateway backend on the node (entity `host`) | TCP 8123 |

`10.0.20.60` is the address of `homeops-01`, and the homelab Cilium does not match node IPs with CIDR selectors (`policy-cidr-match-mode` is empty). The policy therefore selects the local node with the `host` entity; a `/32` rule would drop the traffic. Replacing this with a `toCIDRSet` rule, or running the peer on another node, breaks API access.

## Gateway backend leg (owner decision)

Envoy also judges a Pod's request to `10.0.20.192` against the source Pod's egress to the routed backend (cilium/cilium#47617, PLT-825). With the endpoints above alone, the internal HTTPS hosts answered `403` (measured on 13/12 from a temporary namespace). The policy therefore also allows the namespaces and Pod ports of the internal Gateway backends, plus Hubble UI on 8081, and denies the data-store ports 1883, 3306, 5432, 6379 and 27017. A new backend namespace or port must be added to the list. This is wider than the PLT-843 wording ("no Pod or Service CIDR access"): NetBird routes no Pod CIDR to clients, but the router Pod can reach those namespaces on those ports. A static comparison with the live HTTPRoutes (14/12) finds every internal Pod backend covered. On 14/12 the listed form answered through the peer for 51 internal Gateway hosts (PLT-843).

Home Assistant runs with hostNetwork, so its backend is the node: the policy allows `host` on TCP 8123 for `hassio.smadja.dev` (remote access through NetBird: D-2026-11-15-12). NetBird publishes only TCP 6443 and 50000 on `10.0.20.60`: clients use the Gateway name, not the node port.

A client that accepts the peer routes reaches the four `/32` endpoints through it instead of the LAN. Keep `netbird down` as the fallback for operator access from the LAN.

The shared clusterwide DNS/Kubernetes API policy has an audit-only default-deny setting and an additive `10.0.0.0/8` allow. PLT-843 excludes only the `netbird` namespace from that broad policy; other namespaces and their policy composition remain unchanged. The local Cilium policy selects only `app.kubernetes.io/name=netbird-router` and enforces default deny for its ingress and egress.

The policy gives the router no egress to arbitrary client addresses, so direct peer-to-peer connections cannot be established: expect relayed connections (NetBird relays).

A client that is on the LAN also takes the `/32` routes. Ports outside the NetBird policies and the table above then fail while the routes are selected: SSH to Proxmox is not published by NetBird.

## Client selection (LAN or away)

On the home LAN, deselect the four homelab networks. `oke-api` stays selected.

```bash
netbird networks deselect unifi-api gateway-internal proxmox-api talos-node
```

Away from home, select them again (`-a` keeps the current selection):

```bash
netbird networks select -a unifi-api gateway-internal proxmox-api talos-node
```

Check with `netbird networks list`.

Proven at RUNTIME on 14/12 (PLT-843, Atlas `docs/registre-operations.md`): enrollment, routes, relay, persistence after Pod deletion, and access from an external network on Paul's Mac. NOT_TESTED: another device, a user without the right, a new OIDC or MCP session.
