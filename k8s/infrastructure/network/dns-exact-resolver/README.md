# dns-exact-resolver (PLT-149)

Small CoreDNS that answers **exact** internal names for the split-DNS
local-first contract. It is deployed by GitOps (`infra-network`) in its own
namespace, with one fixed address from `internal-gateway-pool`.

## Contract

For each listed name (no wildcard, no apex, `tv.smadja.dev` excluded):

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

The deployed list remains static, but CI now guards its lifecycle:
`tests/harness/dns-exact-resolver-routes-test.sh` fails when a deployed
HTTPRoute attached to `gateway/internal` (k8s/applications, k8s/infrastructure)
is missing from the list (except `tv.smadja.dev` and the apex), or when a listed
name is referenced by no manifest. On the `homelab-infra` side,
`scripts/plt149/test_unifi_forward_subset.py` checks that the UniFi
`FORWARD_DOMAIN` list is a subset of the local-first names.

## Declarative candidate (inactive)

`scripts/dns/exact-resolver-hostnames.py` derives exact names from eligible
`HTTPRoute` resources attached to `gateway/internal` under `k8s/applications`
and `k8s/infrastructure`. It also reads the serialized `extraResources` in
`k8s/optional/hermes-engineering/values.json`: the optional directory renders
an Application included by `k8s/bootstrap/argocd-root/kustomization.yaml`, and
the generated Application carries the active Hermes Engineering route.
Dormant and staged files are ignored. The apex `smadja.dev` and public
`tv.smadja.dev` remain explicit exceptions because they must keep their
Cloudflare behavior.

Regenerate the candidate with:

```sh
python3 scripts/dns/exact-resolver-hostnames.py --write-candidate
python3 scripts/dns/exact-resolver-hostnames.py --check --show-sets
```

The checked-in `generated-candidate.yaml` contains the derived CoreDNS
`template IN A` fragment, current TTL/VIP, and a comparison with the deployed
allowlist. It is deliberately absent from this Kustomization. The candidate is
A-only; AAAA, HTTPS, and SVCB parity remain unqualified. `--check` reports drift
without failing the repository gate while the current resolver is retained.
Fixture tests use `--strict` to prove that route additions, removals, or lost
exception routes are detected.

As of 13 December 2026, 39 route hostnames are eligible: 37 private names plus
the two exceptions. The deployed list still has 40 names: it is missing
`hermes-engineering.smadja.dev` and has four entries with no eligible active
internal route (`calendar`, `fitness`, `fleet`, and `librechat`). This candidate
delta was found because Hermes' active route is embedded in the optional
chart-values JSON and serialized into the generated root Application, rather
than stored as a standalone YAML in the generator's original scan roots. The
fixture now covers this source form. Do not remove stale names until consumers
and dormant routes have been reconciled.
ExternalDNS-private, UniFi delegation, the live ConfigMap, and Argo remain
unchanged by this candidate.

Before activation, qualify A/AAAA/HTTPS/SVCB behavior, public exceptions,
route lifecycle, LAN/VPN/pod resolution, loop/fallback behavior, and rollback.
Keep ExternalDNS-private until that parity is proven. Until then rollback is to
discard this unreferenced candidate; the deployed resolver remains the source
of answers.

## Qualification matrix (prepared, runtime not proven)

The existing offline contract test checks the Corefile semantics for A,
AAAA, HTTPS and SVCB. For future read-only runtime qualification, the probe can
take the candidate's derived private set with:

```sh
python3 scripts/plt149/check_resolver_nodata.py --names-source candidate
```

This queries the currently serving resolver; it does not deploy or emulate the
candidate. A PASS therefore qualifies only the names and behavior actually
served at probe time. Keep the sentinel check enabled for direct resolver
queries; use `--server 10.0.20.1 --skip-sentinel` only when intentionally
measuring the UniFi forwarding path.

| Scenario | Prepared check | Acceptance evidence | Current status |
| --- | --- | --- | --- |
| Record parity | Probe every candidate private name for A, AAAA, HTTPS (65), and SVCB (64). A must be exactly `10.0.20.192` with TTL 300; the other three must be NOERROR/NODATA. | Per-name results from a path proven to reach the intended resolver; include the public `tv.smadja.dev` control separately. | Static semantics covered; candidate runtime `NOT_PROVEN`. |
| Cold cache | In a planned window, query through UniFi after its DNS cache and the client/browser cache have been cleared; compare with direct resolver results. Record the cache-clear scope and timestamps. | Cold-path private records match direct resolver; no public AAAA/HTTPS record leaks. | `NOT_PROVEN`; cache clearing is an operational action and is not part of this static change. |
| WAN unavailable | With WAN intentionally unavailable in a controlled window, query candidate private names through the normal LAN/VPN path and separately query a public control. | Private A remains the Gateway/internal VIP; no resolver loop/SERVFAIL; public control outcome is recorded as expected for the outage. | `NOT_PROVEN`; no outage was induced. |
| Rollback | In a separately authorized activation exercise, disable only the UniFi `FORWARD_DOMAIN` delegation, verify the prior ExternalDNS-private path and public exceptions, then confirm the candidate remains inactive or revert its deployment. | Delegation is disabled, ExternalDNS-private remains intact, and LAN clients recover the documented pre-activation answers. | `NOT_PROVEN`; no activation or rollback was performed. |

These operational scenarios cannot be established by the fixture tests. No
resolver, UniFi, WAN, cache, delegation, or Argo state was changed for this
candidate.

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

`python3 scripts/plt149/check_resolver_nodata.py` : A = VIP avec TTL 300 (signature du template ; UniFi répond en TTL 5), AAAA/HTTPS/SVCB = NOERROR sans réponse. Piège constaté le 20/11/2026 : depuis le VLAN 10.0.10.0/24, UniFi redirige tout UDP/53 vers lui-même (une IP inexistante comme 10.0.20.199 répond) ; le script détecte ce cas (sortie 3) et la mesure est alors invalide. Le résolveur n'accepte que 10.0.20.1 (CiliumNetworkPolicy) : mesurer via UniFi une fois le forward conditionnel en place (`--server 10.0.20.1 --skip-sentinel`) ou depuis un chemin non intercepté.
