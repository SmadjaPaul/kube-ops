# NetBird homelab routing peer (PLT-843)

The prepared manifests live in `k8s/clusters/homelab/netbird-router/`. They are intentionally dormant: the repository has no homelab cluster ApplicationSet entry for this path. Do not add one until the setup key is promoted from `infrastructure/prd` into the `cluster/prd` configuration read by the homelab `doppler-cluster` store. The value must remain in Doppler and must never be copied into Git, logs, or a terminal.

After the homelab-infra ARC apply has created the source key, an operator whose Doppler identity can read `infrastructure/prd` and write `cluster/prd` can promote it without displaying the value. From the kube-ops checkout, run with shell tracing disabled:

```bash
bash scripts/doppler-safe.sh run --only NETBIRD_SETUP_KEY_HOMELAB_ROUTER -p infrastructure -c prd -- sh -c 'printf %s "$NETBIRD_SETUP_KEY_HOMELAB_ROUTER" | bash scripts/doppler-safe.sh set NETBIRD_SETUP_KEY_HOMELAB_ROUTER -p cluster -c prd'
bash scripts/doppler-safe.sh has NETBIRD_SETUP_KEY_HOMELAB_ROUTER -p cluster -c prd
```

The first command streams the selected source value directly to the existing stdin-only `set` helper; `run` masks command output. The second confirms only the destination key name is present. If the current identity cannot write `cluster/prd`, the Doppler project owner must grant/perform that authorized write. Do not use `doppler secrets get`, shell tracing, or a clipboard for this transfer. Promote only after the source key exists; its seven-day expiry starts at creation.

After the promotion is confirmed without displaying the value, a follow-up change can add this path to the homelab infrastructure ApplicationSet. The first sync enrolls one peer in the `Homelab Routers` NetBird group; its durable peer identity is stored in `/var/lib/netbird-router` on `homeops-01`. The current homelab substrate declares one Talos node (`homeops-01`), and the Deployment pins to it so normal rescheduling cannot lose the node-local identity. The setup key is one-off, usage-limited, and expires after seven days. Replacing or reprovisioning the node requires a new key and a deliberate identity recovery/re-enrollment plan.

Admission review: the namespace explicitly uses the `privileged` Pod Security level required because `baseline` and `restricted` both refuse the added `NET_ADMIN` capability; the container is not `privileged: true`, has no host network, and disables privilege escalation. The image runs rootful with `NET_ADMIN` only. NetBird documents `SYS_ADMIN` and `SYS_RESOURCE` for its eBPF mode; they are not granted, and routing without them is NOT_PROVEN until activation; a narrow Semgrep exception documents that requirement. Its root filesystem is read-only, state is on the declared hostPath, runtime socket is on memory `emptyDir`, and logs go to stdout. The hostPath baseline check is audit-only; the existing OKE router uses the same hostPath pattern. No cluster access or admission-server probe was run.

The router CiliumNetworkPolicy allows DNS through CoreDNS, NetBird Cloud control/STUN/relay traffic on the documented client ports, and only these private destination and port pairs:

| Endpoint | Allowed ports |
| --- | --- |
| UniFi `10.0.20.1` | TCP 443, TCP/UDP 53 |
| Proxmox `10.0.20.51` | TCP 8006 |
| Talos/Kubernetes API `10.0.20.60` (entity `host`) | TCP 6443, TCP 50000 |
| Internal Gateway `10.0.20.192` | TCP 443 |

`10.0.20.60` is the address of `homeops-01`, and the homelab Cilium does not match node IPs with CIDR selectors (`policy-cidr-match-mode` is empty). The policy therefore selects the local node with the `host` entity; a `/32` rule would drop the traffic. Replacing this with a `toCIDRSet` rule, or running the peer on another node, breaks API access.

## Gateway backend leg (owner decision)

Envoy also judges a Pod's request to `10.0.20.192` against the source Pod's egress to the routed backend (cilium/cilium#47617, PLT-825). With the endpoints above alone, the internal HTTPS hosts answered `403` (measured on 13/12 from a temporary namespace). The policy therefore also allows the namespaces and Pod ports of the internal Gateway backends, plus Hubble UI on 8081, and denies the data-store ports 1883, 3306, 5432, 6379 and 27017. A new backend namespace or port must be added to the list. This is wider than the PLT-843 wording ("no Pod or Service CIDR access"): NetBird routes no Pod CIDR to clients, but the router Pod can reach those namespaces on those ports. The listed form is NOT_TESTED at runtime.

Home Assistant runs with hostNetwork, so its backend is the node: `hassio.smadja.dev` still answers `403` through this policy, which does not allow `host` on 8123.

Once the peer is active, a client that accepts its routes reaches the four `/32` endpoints through it instead of the LAN. Keep `netbird down` as the fallback for operator access from the LAN.

The shared clusterwide DNS/Kubernetes API policy has an audit-only default-deny setting and an additive `10.0.0.0/8` allow. PLT-843 excludes only the `netbird` namespace from that broad policy; other namespaces and their policy composition remain unchanged. The local Cilium policy selects only `app.kubernetes.io/name=netbird-router` and enforces default deny for its ingress and egress.

Peer enrollment, Argo reconciliation, NetBird routes, relay and access from an external network are NOT_PROVEN.
