#!/usr/bin/env python3
"""Compare the exact-name resolver allowlist with the live internal HTTPRoutes.

Input is the JSON of `bash scripts/kubectl-ro.sh get httproute -A -o json`, read
from a file or from stdin. The live objects are the only complete source: routes also come from Helm
charts, generated Applications, tenant templates and previews, which a scan of the
Git manifests does not see.

Read-only: no cluster access of its own, no file written, no DNS change.
--fragment prints the CoreDNS `template IN A` block for the derived names.
--strict exits 1 when the allowlist differs from the derived set.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

DOMAIN = "smadja.dev"
CONFIGMAP = "k8s/infrastructure/network/dns-exact-resolver/configmap.yaml"
# Internal routes that must keep their public DNS answers (PLT-149).
PUBLIC_EXCEPTIONS = {"smadja.dev", "tv.smadja.dev"}
EXACT = re.compile(r"^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+" + re.escape(DOMAIN) + "$")
ALLOWLIST = re.compile(r'template IN A smadja\.dev \{\s*match "\^\(([^)]*)\)\[\.\]\$"')


class ContractError(Exception):
    pass


def private_hostnames(routes: dict) -> set[str]:
    """Hostnames of the routes attached to gateway/internal, public exceptions removed."""
    items = routes.get("items") if isinstance(routes, dict) else None
    if not isinstance(items, list):
        raise ContractError("input is not a `kubectl get httproute -A -o json` list")
    hosts: set[str] = set()
    for route in items:
        namespace = route.get("metadata", {}).get("namespace", "default")
        spec = route.get("spec", {})
        # Gateway API, ParentReference.namespace: "When unspecified, this refers
        # to the local namespace of the Route." So {name: internal} without a
        # namespace means gateway/internal only for a route that lives in
        # `gateway`; elsewhere it names <route namespace>/internal.
        if not any(
            parent.get("name") == "internal" and parent.get("namespace", namespace) == "gateway"
            for parent in spec.get("parentRefs", [])
        ):
            continue
        for host in spec.get("hostnames", []):
            host = host.lower()
            if host != DOMAIN and not host.endswith("." + DOMAIN):
                continue
            if host in PUBLIC_EXCEPTIONS:
                continue
            if not EXACT.fullmatch(host):
                raise ContractError(f"non-exact hostname cannot be delegated: {host}")
            hosts.add(host)
    # An empty set would read as "remove every name": refuse it.
    if not hosts:
        raise ContractError("no internal hostname found in the input")
    return hosts


def allowlist(root: Path) -> set[str]:
    match = ALLOWLIST.search((root / CONFIGMAP).read_text(encoding="utf-8"))
    if not match:
        raise ContractError(f"{CONFIGMAP}: exact A template not found")
    return {name.replace("[.]", ".") for name in match.group(1).split("|")}


def fragment(hosts: set[str]) -> str:
    alternatives = "|".join(name.replace(".", "[.]") for name in sorted(hosts))
    return "\n".join(
        (
            "template IN A smadja.dev {",
            f'    match "^({alternatives})[.]$"',
            '    answer "{{ .Name }} 300 IN A 10.0.20.192"',
            "    rcode NOERROR",
            "    fallthrough",
            "}",
        )
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("routes", help="HTTPRoute list as JSON, or - for stdin")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--fragment", action="store_true")
    parser.add_argument("--strict", action="store_true")
    args = parser.parse_args(argv)
    try:
        source = sys.stdin.read() if args.routes == "-" else Path(args.routes).read_text(encoding="utf-8")
        derived = private_hostnames(json.loads(source))
        current = allowlist(args.root)
    except (ContractError, OSError, json.JSONDecodeError, AttributeError, TypeError) as exc:
        print(f"DNS_PRIVATE_HOSTNAMES_CHECK=FAIL reason={exc}", file=sys.stderr)
        return 2
    if args.fragment:
        print(fragment(derived))
        return 0
    missing = sorted(derived - current)
    stale = sorted(current - derived)
    status = "DRIFT" if missing or stale else "PASS"
    print(f"DNS_PRIVATE_HOSTNAMES_CHECK={status} derived={len(derived)} current={len(current)}")
    if missing:
        print("missing_from_current=" + ",".join(missing))
    if stale:
        print("stale_in_current=" + ",".join(stale))
    return 1 if args.strict and status == "DRIFT" else 0


if __name__ == "__main__":
    raise SystemExit(main())
