# dns-exact-resolver (PLT-149)

Small CoreDNS that answers **exact** internal names for the split-DNS
local-first contract. It is deployed by GitOps (`infra-network`) in its own
namespace, with one fixed address from `internal-gateway-pool`.

## Contract

`tv.smadja.dev` stays public for Internet clients; hybrid access and its
validation matrix: [docs/operations/polyfin-acces-hybride.md](../../../../docs/operations/polyfin-acces-hybride.md).
Only LAN and NetBird clients reach this resolver (through the UniFi or NetBird
delegation). Internet clients never query it: they keep the public Cloudflare answers.

For each listed name (no wildcard, no apex):

| Type | Answer |
| ---- | ------ |
| A | `10.0.20.192` (Gateway/internal VIP), TTL 300 |
| AAAA, HTTPS (65), SVCB (64) | NOERROR with no record (NODATA) |

Every other type of a listed name, and every name below it, answers NOERROR with
no record. Any other name falls through to `forward . 10.0.20.1` (UniFi).

Address: `10.0.20.194` port 53 (LB IP pinned by `lbipam.cilium.io/ips`; the pod
listens on 1053 as non-root, the Service maps 53 to it). `.192` is the
Gateway/internal VIP and `.193` the Gateway/external VIP.

## Why it exists

UniFi answers `A` correctly through ExternalDNS, but cannot return NODATA for
AAAA/HTTPS/SVCB (its record types are A, AAAA with a real IPv6, CNAME, MX, TXT,
SRV and FORWARD_DOMAIN). Browsers then receive the public Cloudflare AAAA and
HTTPS records. UniFi delegates the listed names here through a FORWARD_DOMAIN
policy (`homelab-infra#642`, disabled by default).

## No loop

- The resolver forwards only to UniFi (`10.0.20.1`), never to kube-dns
  (`10.96.0.10`). The pod uses `dnsPolicy: Default`.
- kube-dns forwards to UniFi, and UniFi forwards only the listed names here.
- The resolver answers listed names and their subtrees itself, for every type, and
  never forwards them. UniFi delegates the whole subtree: before the `ANY` block,
  one `TXT` or `MX` query looped between UniFi and the resolver (08/12/2026).
- Invariant: the UniFi FORWARD_DOMAIN list must be a subset of the names in
  this resolver. A name forwarded by UniFi but missing here would bounce between
  UniFi and the resolver.

## Lists to keep in sync

The name list lives in the five `template` blocks of the Corefile (one regex,
identical in the four typed blocks; the `ANY` block adds the subtrees). The
contract test checks that. The UniFi list
(`split_dns_forward.domains` in `homelab-infra`) must be a subset of it.
`tests/harness/dns-exact-resolver-contract-test.sh` checks the rendered manifests.

The list is static, but CI now guards its lifecycle:
`tests/harness/dns-exact-resolver-routes-test.sh` fails when a deployed
HTTPRoute attached to `gateway/internal` (k8s/applications, k8s/infrastructure)
is missing from the list (except the apex), or when a listed
name is referenced by no manifest. On the `homelab-infra` side,
`scripts/plt149/test_unifi_forward_subset.py` checks that the UniFi
`FORWARD_DOMAIN` list is a subset of the local-first names.

## Compare with the live routes

The CI guard above reads Git manifests only. It does not see routes produced by
Helm charts, generated Applications, tenant templates or previews. Before any
change of the list, compare it with the live objects through the controlled
read-only path (`scripts/kubectl-ro.sh`):

```sh
bash scripts/kubectl-ro.sh get httproute -A -o json | python3 scripts/dns/exact-resolver-hostnames.py -
```

`--fragment` prints the CoreDNS `template IN A` block for the live names. The tool
changes nothing: the ConfigMap and the UniFi `FORWARD_DOMAIN` list are still
edited by hand, and UniFi must stay a subset of the resolver list. AAAA, HTTPS
and SVCB parity is checked by `scripts/plt149/check_resolver_nodata.py`.

## Activation order (never reverse)

1. Merge this root and let it reconcile. Prove the resolver directly on its IP,
   with TYPE65 and TYPE64 queries (macOS dig 9.10 does not query them correctly):
   `dig @10.0.20.194 -t A media.smadja.dev +short` -> `10.0.20.192`
   `dig @10.0.20.194 -t AAAA media.smadja.dev` -> NOERROR, no answer
   `dig @10.0.20.194 -t TYPE65 media.smadja.dev` -> NOERROR, no answer
   `dig @10.0.20.194 -t TYPE64 media.smadja.dev` -> NOERROR, no answer
   `dig @10.0.20.194 -t A example.com +short` -> a non-empty public answer
2. Only then set `enabled = true` for `media.smadja.dev` in `homelab-infra#642`.
3. Check `scripts/plt149/check_expected_records.py target` from LAN and VPN,
   Brave with DoH, and a WAN-down test.

## Rollback

Set `enabled = false` in `homelab-infra#642` (UniFi drops only the FORWARD_DOMAIN
policy). Then revert this root if needed. ExternalDNS A records and TXT ownership
are not touched.

## Limits

- The cluster is powered off at night. Forwarded names do not resolve during
  that window. Declared accepted limitation for PLT-149.
- Single node and single replica: a restart gives a short LAN DNS gap for the
  listed names.
- Metrics (9153) are scraped through `dns-exact-resolver-metrics` + a ServiceMonitor
  (NetworkPolicy allows the monitoring namespace). Alerts in `prometheusrule.yaml`:
  `DnsExactResolverDown`, `DnsExactResolverServfail` (> 5 %), `DnsExactResolverHighLatency`
  (p95 > 500 ms). Query logging stays at `class error` (no per-query sampling:
  one replica, and the PromQL counters give the rcode split).

## Preuve runtime (PLT-149)

`python3 scripts/plt149/check_resolver_nodata.py` : A = VIP avec TTL 300 (signature du template ; UniFi répond en TTL 5), AAAA/HTTPS/SVCB = NOERROR sans réponse. Piège constaté le 20/11/2026 : depuis le VLAN 10.0.10.0/24, UniFi redirige tout UDP/53 vers lui-même (une IP inexistante comme 10.0.20.199 répond) ; le script détecte ce cas (sortie 3) et la mesure est alors invalide. Le résolveur n'accepte que 10.0.20.1 (CiliumNetworkPolicy) : mesurer via UniFi une fois le forward conditionnel en place (`--via-unifi`) ou depuis un chemin non intercepté.

`--via-unifi` donne ce que reçoit un client du LAN : le A vient alors du record ExternalDNS d'UniFi (TTL 5), le TTL ne prouve donc rien. La délégation est prouvée par un sous-nom (`plt149-probe.<nom>`) : NODATA s'il atteint le résolveur, réponse publique du wildcard sinon. Les pods passent par le même chemin (CoreDNS `forward . 10.0.20.1`).
