# NetBird homelab routing peer (PLT-843)

The prepared manifests live in `k8s/clusters/homelab/netbird-router/`. They are intentionally dormant: the repository has no homelab cluster ApplicationSet entry for this path. Do not add one until the setup key is promoted from `infrastructure/prd` into the `cluster/prd` configuration read by the homelab `doppler-cluster` store. The value must remain in Doppler and must never be copied into Git, logs, or a terminal.

After the homelab-infra ARC apply has created the source key, an operator whose Doppler identity can read `infrastructure/prd` and write `cluster/prd` can promote it without displaying the value. From the kube-ops checkout, run with shell tracing disabled:

```bash
bash scripts/doppler-safe.sh run --only NETBIRD_SETUP_KEY_HOMELAB_ROUTER -p infrastructure -c prd -- sh -c 'printf %s "$NETBIRD_SETUP_KEY_HOMELAB_ROUTER" | bash scripts/doppler-safe.sh set NETBIRD_SETUP_KEY_HOMELAB_ROUTER -p cluster -c prd'
bash scripts/doppler-safe.sh has NETBIRD_SETUP_KEY_HOMELAB_ROUTER -p cluster -c prd
```

The first command streams the selected source value directly to the existing stdin-only `set` helper; `run` masks command output. The second confirms only the destination key name is present. If the current identity cannot write `cluster/prd`, the Doppler project owner must grant/perform that authorized write. Do not use `doppler secrets get`, shell tracing, or a clipboard for this transfer. Promote only after the source key exists; its seven-day expiry starts at creation.

After the promotion is confirmed without displaying the value, a follow-up change can add this path to the homelab infrastructure ApplicationSet. The first sync enrolls one peer in the `Homelab Routers` NetBird group; its durable peer identity is stored in `/var/lib/netbird-router` on `homeops-01`. The current homelab substrate declares one Talos node (`homeops-01`), and the Deployment pins to it so normal rescheduling cannot lose the node-local identity. The setup key is one-off, usage-limited, and expires after seven days. Replacing or reprovisioning the node requires a new key and a deliberate identity recovery/re-enrollment plan.

Admission review: the namespace explicitly uses the `privileged` Pod Security level required for `NET_ADMIN`, `SYS_ADMIN`, and `SYS_RESOURCE`; the container is not `privileged: true`, has no host network, and disables privilege escalation. The standard NetBird routing image runs rootful with the minimum documented capabilities; a narrow Semgrep exception documents that requirement. Its root filesystem is read-only, state is on the declared hostPath, runtime socket is on memory `emptyDir`, and logs go to stdout. The hostPath baseline check is audit-only; the existing OKE router uses the same hostPath pattern. No cluster access or admission-server probe was run.

The router CiliumNetworkPolicy allows DNS through CoreDNS, NetBird Cloud control/STUN/relay traffic on the documented client ports, and only these private destination and port pairs:

| Endpoint | Allowed ports |
| --- | --- |
| UniFi `10.0.20.1` | TCP 443, TCP/UDP 53 |
| Proxmox `10.0.20.51` | TCP 8006 |
| Talos/Kubernetes API `10.0.20.60` (entity `host`) | TCP 6443, TCP 50000 |
| Internal Gateway `10.0.20.192` | TCP 443 |

`10.0.20.60` is the address of `homeops-01`, and the homelab Cilium does not match node IPs with CIDR selectors (`policy-cidr-match-mode` is empty). The policy therefore selects the local node with the `host` entity; a `/32` rule would drop the traffic. Replacing this with a `toCIDRSet` rule, or running the peer on another node, breaks API access.

Known limit before activation: traffic sent to the internal Gateway `10.0.20.192` is also checked by Envoy against the source pod's egress to the final backend pod (same behaviour as the Grist hairpin, PLT-825). This policy allows the Gateway address only, so HTTPS requests through the peer are expected to receive `403 Access denied` until backend egress is decided. Qualify it first with `curl --resolve <internal-host>:443:10.0.20.192` through the peer. Runtime: NOT_PROVEN.

Once the peer is active, a client that accepts its routes reaches the four `/32` endpoints through it instead of the LAN. Keep `netbird down` as the fallback for operator access from the LAN.

The shared clusterwide DNS/Kubernetes API policy has an audit-only default-deny setting and an additive `10.0.0.0/8` allow. PLT-843 excludes only the `netbird` namespace from that broad policy; other namespaces and their policy composition remain unchanged. The local Cilium policy selects only `app.kubernetes.io/name=netbird-router` and enforces default deny for its ingress and egress.

Evidence in this change is static only. It does not show that the key has been promoted, that Argo has reconciled the resources, or that NetBird routes work at runtime.
