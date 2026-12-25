---
title: Local-first access and private DNS
description: Canonical contract for LAN-first service access, public Cloudflare exposure, and GitOps-managed private DNS.
---

# Local-first access and private DNS

The homelab is local-first: a WAN outage must not make self-managed applications unreachable from the LAN merely because their normal public path uses Cloudflare.

## Ownership

`homelab-infra` owns the physical LAN, UniFi, DHCP/firewall policy, and the network capability Kubernetes consumes. It doesn't own application hostnames.

`kube-ops` owns application exposure through Gateway API. Each internal name also needs a `homelab-infra` change: the UniFi delegation, and Cloudflare Access before an `external` route (default for the family). Steps and order: [golden path](https://github.com/SmadjaPaul/kube-ops/blob/main/docs/golden-paths/acces-reseau.md).

## Exposure classes

| Class | Gateway API | Private DNS | Public edge |
| --- | --- | --- | --- |
| Cluster only | No HTTPRoute | None | None |
| LAN only | `internal` | Yes | No attached external route |
| LAN and remote | `internal` + `external` | Yes | Cloudflare wildcard tunnel |
| Remote only | `external` only | No | Cloudflare wildcard tunnel |

User-facing self-managed applications should normally attach to the `internal` Gateway. Attaching to `external` is an explicit additional capability, not the default.

Cluster-only services (no HTTPRoute) such as databases, Redis, and vector stores should use Kubernetes Services directly unless an operator-facing route has a demonstrated need.

## Private DNS, existing implementation and simplification target

The existing private DNS flow (before `PLT-149` exact-name forwarding) is:

```plaintext
HTTPRoute
  -> Gateway/internal
  -> private ExternalDNS
  -> UniFi local DNS
  -> internal Gateway VIP
```

Private ExternalDNS must derive names from Gateway API desired state and select only routes attached to `Gateway/internal`. It writes only the A record and its ownership TXT: the exact-name resolver (`kube-ops`) and the UniFi delegation (`homelab-infra`) are still two hand-kept lists.

The public flow remains:

```plaintext
public *.smadja.dev
  -> Cloudflare DNS
  -> Cloudflare Tunnel
  -> Gateway/external
```

The same FQDN can therefore resolve to the internal Gateway on the LAN and to Cloudflare from the Internet.

The current exact-name resolver and UniFi `FORWARD_DOMAIN` rules also prevent public AAAA/HTTPS/SVCB answers for local hosts. The target is one logical private authority, with all eligible names and delegations derived from HTTPRoutes (including explicit annotations/exclusions). Evaluate native authoritative zones and eliminate redundant manual lists; retain private ExternalDNS until full record lifecycle and rollback parity is demonstrated. Don't mask the public apex, Workers, `tv` or other public-only/OKE names. No forwarding loop for locally authoritative names. See `PLT-149`.

## Remote private access (`PLT-710`)

Owner decision (`D-2026-12-12-01`): reuse the OKE pattern, one NetBird account, Paul as the only human Admin, one routing peer in each Kubernetes cluster. The homelab peer is a dedicated workload, not an N100 dependency or extra VM. Use existing NetBird Networks/ESO/one-off setup key and preserve persistent peer identity. Route the internal Gateway VIP (HTTPS), UniFi DNS (UDP/TCP 53) and private Kubernetes/admin endpoints as needed. Don't advertise all pod/service CIDRs or the entire LAN by default; cluster administration is via Kubernetes API and RBAC. Conditional DNS for the private domains uses UniFi, not a second application inventory. No new public routes for administration, no general admin VPN access for autonomous workers. A stopped cluster can make this VPN path unavailable; keep direct LAN recovery and OKE Bastion. Validate from an actual remote network including OAuth/MCP, and preserve OKE.

## Internal Gateway

The internal Gateway needs a stable, LAN-reachable address. The target implementation uses upstream Cilium primitives:

- LoadBalancer IPAM for a bounded LAN address pool;
- L2 announcement for the internal Gateway address;
- Gateway API listeners for required HTTP/TCP protocols.

The concrete address and pool must be selected from live network evidence. Don't guess or hard-code an unverified free address.

## UniFi and AdGuard

UniFi remains the LAN DNS entry point. The current A/TXT synchronization and exact-name resolver are migration state; `PLT-149` must qualify a single logical private application authority before removing any existing mechanism.

AdGuard remains useful for DNS filtering and caching, but application-specific DNS rewrites must not become a second application registry. Legacy rewrites can remain during migration and are removed only after the private ExternalDNS path is proven.

## Offline contract

A WAN outage should preserve:

- local DNS for self-managed applications;
- TLS to the internal Gateway;
- Authentik login for applications using local OIDC;
- access to local application data;
- Home Assistant and local automation paths.

Features that inherently require external services can still degrade, such as SaaS LLM calls, Internet search, external SMTP, or third-party cloud APIs.

## Communication patterns beyond exposure

Use Service DNS and least-privilege Cilium policies/technical credentials for ordinary same-cluster APIs. Use canonical HTTPS issuer and resource URLs for OAuth/OIDC/MCP, and the KEDA interceptor where wake-up is required. MCP and LLM gateway instances remain separate; OAuth profile identity and injected upstream credentials don't establish native end-to-end OBO. Scope egress to the actual service identity and port when needed (`PLT-839`); never generalize Hermes allowances to other workloads. Explicitly authorize inbound webhooks; validate signatures and idempotence. Cross-cluster workload connectivity and event delivery are distinct from the admin VPN and need concrete requirements, not additional components by default.

The global human/agent golden path is published from [Atlas](https://github.com/SmadjaPaul/Atlas) in RHDH TechDocs; `PLT-808` tracks the contract and `PLT-684` tracks runtime evidence.

## Migration gates

Don't remove an existing external route merely to make a service private until the replacement LAN path has been proven.

The migration order is:

1. prove a stable internal Gateway VIP;
2. prove private ExternalDNS writes the expected UniFi records;
3. prove LAN TLS and Authentik callbacks using the normal FQDN;
4. prove representative applications on LAN;
5. only then remove unnecessary external Gateway attachments;
6. run an offline/WAN-loss acceptance test.

DNS is discovery and routing. The security boundary remains Gateway attachment, application authentication, and network policy.
