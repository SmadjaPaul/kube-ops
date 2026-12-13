# NetBird homelab routing peer (PLT-843)

The prepared manifests live in `k8s/clusters/homelab/netbird-router/`. They are intentionally dormant: the repository has no homelab cluster ApplicationSet entry for this path. Do not add one until the setup key is promoted from `infrastructure/prd` into the `cluster/prd` configuration read by the homelab `doppler-cluster` store. The value must remain in Doppler and must never be copied into Git, logs, or a terminal.

After the promotion is confirmed without displaying the value, a follow-up change can add this path to the homelab infrastructure ApplicationSet. The first sync enrolls one peer in the `Homelab Routers` NetBird group; its durable peer identity is stored in `/var/lib/netbird-router` on `homeops-01`. The current homelab substrate declares one Talos node (`homeops-01`), and the Deployment pins to it so normal rescheduling cannot lose the node-local identity. The setup key is one-off, usage-limited, and expires after seven days. Replacing or reprovisioning the node requires a new key and a deliberate identity recovery/re-enrollment plan.

Admission review: the namespace explicitly uses the `privileged` Pod Security level required for `NET_ADMIN`, `SYS_ADMIN`, and `SYS_RESOURCE`; the container is not `privileged: true`, has no host network, and disables privilege escalation. The standard NetBird routing image runs rootful with the minimum documented capabilities; a narrow Semgrep exception documents that requirement. Its root filesystem is read-only, state is on the declared hostPath, runtime socket is on memory `emptyDir`, and logs go to stdout. The hostPath baseline check is audit-only; the existing OKE router uses the same hostPath pattern. No cluster access or admission-server probe was run.

The router CiliumNetworkPolicy allows DNS through CoreDNS, NetBird Cloud control/STUN/relay traffic on the documented client ports, and only these private destination `/32` and port pairs:

| Endpoint | Allowed ports |
| --- | --- |
| UniFi `10.0.20.1` | TCP 443, TCP/UDP 53 |
| Proxmox `10.0.20.51` | TCP 8006 |
| Talos/Kubernetes API `10.0.20.60` | TCP 6443, TCP 50000 |
| Internal Gateway `10.0.20.192` | TCP 443 |

The shared clusterwide DNS/Kubernetes API policy has an audit-only default-deny setting and an additive `10.0.0.0/8` allow. PLT-843 excludes only the `netbird` namespace from that broad policy; other namespaces and their policy composition remain unchanged. The local Cilium policy selects only `app.kubernetes.io/name=netbird-router` and enforces default deny for its ingress and egress.

Evidence in this change is static only. It does not show that the key has been promoted, that Argo has reconciled the resources, or that NetBird routes work at runtime.
