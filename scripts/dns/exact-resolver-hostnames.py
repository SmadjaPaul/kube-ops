#!/usr/bin/env python3
"""Derive private exact-resolver hostnames from internal HTTPRoutes.

This command is intentionally read-only. By default it prints the deterministic
CoreDNS match expression; --check compares that derived set with the current
exact-name A template without changing the ConfigMap. Differences are reported
but do not fail the repository gate until the existing DNS state is reconciled.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any, Iterable

import yaml


DOMAIN = "smadja.dev"
ROUTE_ROOTS = ("k8s/applications", "k8s/infrastructure")
# Hermes Engineering's active Argo Application is generated from this values
# file; its HTTPRoute is serialized under extraResources instead of as a YAML
# manifest in the normal application/infrastructure trees.
ROUTE_JSON_SOURCES = ("k8s/optional/hermes-engineering/values.json",)
CONFIGMAP = "k8s/infrastructure/network/dns-exact-resolver/configmap.yaml"
CANDIDATE = "k8s/infrastructure/network/dns-exact-resolver/generated-candidate.yaml"

# These names intentionally have Gateway/internal routes but must keep their
# public DNS behavior. They stay explicit here so route lifecycle changes fail
# --check until the exception is deliberately reviewed.
PUBLIC_EXCEPTIONS = {
    "smadja.dev": "Cloudflare/website-owned apex; preserve public apex DNS",
    "tv.smadja.dev": "explicitly public TV service; preserve Cloudflare response",
}

FQDN_RE = re.compile(r"^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$")
CORE_DNS_MATCH_RE = re.compile(
    r'template\s+IN\s+A\s+smadja\.dev\s*\{\s*match\s+"([^\"]+)"',
    re.MULTILINE,
)
CORE_DNS_ANSWER_RE = re.compile(
    r'template\s+IN\s+A\s+smadja\.dev\s*\{.*?answer\s+"\{\{\s*\.Name\s*\}\}\s+(\d+)\s+IN\s+A\s+([0-9.]+)"',
    re.MULTILINE | re.DOTALL,
)


class ContractError(Exception):
    """Invalid source data or route/allowlist drift."""


class LiteralString(str):
    """Multiline YAML scalar rendered in a human-usable block."""


class CandidateDumper(yaml.SafeDumper):
    pass


def represent_literal_string(dumper: CandidateDumper, value: LiteralString) -> Any:
    return dumper.represent_scalar("tag:yaml.org,2002:str", value, style="|")


CandidateDumper.add_representer(LiteralString, represent_literal_string)


def yaml_documents(path: Path) -> Iterable[Any]:
    try:
        with path.open(encoding="utf-8") as handle:
            yield from yaml.safe_load_all(handle)
    except (OSError, yaml.YAMLError) as exc:
        raise ContractError(f"{path}: cannot parse YAML: {exc}") from exc


def active_route_files(root: Path) -> list[Path]:
    files: set[Path] = set()
    for relative_root in ROUTE_ROOTS:
        route_root = root / relative_root
        if not route_root.is_dir():
            continue
        for path in route_root.rglob("*"):
            if not path.is_file() or path.suffix not in {".yaml", ".yml"}:
                continue
            if ".dormant." in path.name or ".staged." in path.name:
                continue
            if "charts" in path.parts or "templates" in path.parts:
                continue
            # Application trees also contain non-Kubernetes YAML (for example
            # Home Assistant's !include config). Only parse files declaring an
            # HTTPRoute resource; ordinary app configuration is outside scope.
            try:
                text = path.read_text(encoding="utf-8")
            except OSError as exc:
                raise ContractError(f"{path}: cannot read YAML: {exc}") from exc
            if not re.search(r"(?m)^\s*kind:\s*HTTPRoute\s*(?:#.*)?$", text):
                continue
            files.add(path)
    return sorted(files)


def eligible_private_hostnames(root: Path) -> set[str]:
    hosts: set[str] = set()

    def collect(path: Path, document: Any) -> None:
        if not isinstance(document, dict) or document.get("kind") != "HTTPRoute":
            return
        metadata = document.get("metadata") or {}
        route_namespace = metadata.get("namespace", "default")
        spec = document.get("spec") or {}
        parent_refs = spec.get("parentRefs") or []
        internal = any(
            isinstance(parent, dict)
            and parent.get("name") == "internal"
            and parent.get("namespace", route_namespace) == "gateway"
            for parent in parent_refs
        )
        if not internal:
            return
        for hostname in spec.get("hostnames") or []:
            if not isinstance(hostname, str):
                raise ContractError(f"{path}: HTTPRoute hostname must be a string")
            if hostname == DOMAIN or hostname.endswith("." + DOMAIN):
                if not FQDN_RE.fullmatch(hostname):
                    raise ContractError(f"{path}: unsupported non-exact hostname {hostname!r}")
                hosts.add(hostname.lower())

    for path in active_route_files(root):
        for document in yaml_documents(path):
            collect(path, document)

    for relative_path in ROUTE_JSON_SOURCES:
        path = root / relative_path
        try:
            source = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise ContractError(f"{path}: cannot parse generated route source: {exc}") from exc
        for document in source.get("extraResources", []):
            collect(path, document)
    return hosts


def current_allowlist(root: Path) -> set[str]:
    path = root / CONFIGMAP
    try:
        documents = list(yaml_documents(path))
    except ContractError:
        raise
    configmap = next(
        (
            item
            for item in documents
            if isinstance(item, dict)
            and item.get("kind") == "ConfigMap"
            and (item.get("metadata") or {}).get("name") == "dns-exact-resolver"
        ),
        None,
    )
    if configmap is None:
        raise ContractError(f"{path}: ConfigMap/dns-exact-resolver not found")
    corefile = (configmap.get("data") or {}).get("Corefile", "")
    match = CORE_DNS_MATCH_RE.search(corefile)
    if match is None:
        raise ContractError(f"{path}: exact A template match expression not found")
    expression = match.group(1)
    if not (expression.startswith("^(") and expression.endswith(")[.]$")):
        raise ContractError(f"{path}: expected an exact-name alternation, got {expression!r}")
    body = expression[2 : -len(")[.]$")]
    names = [name.replace("[.]", ".") for name in body.split("|")]
    if not names or len(names) != len(set(names)):
        raise ContractError(f"{path}: exact-name allowlist is empty or contains duplicates")
    for name in names:
        if not FQDN_RE.fullmatch(name) or not name.endswith("." + DOMAIN):
            raise ContractError(f"{path}: unsupported allowlist hostname {name!r}")
    return set(names)


def current_target(root: Path) -> dict[str, Any]:
    path = root / CONFIGMAP
    documents = list(yaml_documents(path))
    configmap = next(
        (
            item
            for item in documents
            if isinstance(item, dict)
            and item.get("kind") == "ConfigMap"
            and (item.get("metadata") or {}).get("name") == "dns-exact-resolver"
        ),
        None,
    )
    corefile = ((configmap or {}).get("data") or {}).get("Corefile", "")
    answer = CORE_DNS_ANSWER_RE.search(corefile)
    if answer is None:
        raise ContractError(f"{path}: exact A answer with TTL and IPv4 address not found")
    return {"recordType": "A", "ttlSeconds": int(answer.group(1)), "address": answer.group(2)}


def derive(root: Path) -> tuple[set[str], set[str], set[str]]:
    eligible = eligible_private_hostnames(root)
    exception_names = set(PUBLIC_EXCEPTIONS)
    stale_exceptions = exception_names - eligible
    if stale_exceptions:
        names = ", ".join(sorted(stale_exceptions))
        raise ContractError(f"explicit public exceptions have no Gateway/internal route: {names}")
    return eligible, exception_names, eligible - exception_names


def candidate_document(root: Path) -> dict[str, Any]:
    eligible, exceptions, derived = derive(root)
    current = current_allowlist(root)
    missing = derived - current
    stale = current - derived
    target = current_target(root)
    return {
        "schemaVersion": 1,
        "source": {
            "routeRoots": list(ROUTE_ROOTS),
            "generatedRouteSources": list(ROUTE_JSON_SOURCES),
            "eligibility": "HTTPRoute with parentRef gateway/internal; dormant and staged files excluded",
        },
        "target": target,
        "resolverConfigFragment": LiteralString(corefile_fragment(derived, target)),
        "parity": {
            "generatedRecordTypes": ["A"],
            "notQualified": ["AAAA", "HTTPS", "SVCB"],
            "status": "A-only candidate; full record-type parity and cutover are NOT_QUALIFIED",
        },
        "eligibleHostnames": sorted(eligible),
        "privateHostnames": sorted(derived),
        "publicExceptions": [
            {"hostname": name, "reason": PUBLIC_EXCEPTIONS[name]}
            for name in sorted(exceptions)
        ],
        "comparison": {
            "currentExactAllowlist": sorted(current),
            "additions": sorted(missing),
            "removals": sorted(stale),
            "changed": [],
            "unchanged": sorted(derived & current),
        },
        "activation": {
            "status": "NOT_ACTIVE",
            "note": "Candidate only. The deployed CoreDNS ConfigMap, ExternalDNS-private, routes, and DNS behavior are unchanged.",
        },
        "rollback": {
            "status": "NOT_REQUIRED",
            "note": "No runtime resource is changed. Discard this generated candidate; the existing CoreDNS ConfigMap remains the serving configuration.",
        },
    }


def candidate_text(root: Path) -> str:
    return yaml.dump(candidate_document(root), Dumper=CandidateDumper, sort_keys=False, allow_unicode=True, width=1000)


def corefile_fragment(hostnames: set[str], target: dict[str, Any]) -> str:
    alternatives = "|".join(name.replace(".", "[.]") for name in sorted(hostnames))
    return "\n".join(
        (
            "template IN A smadja.dev {",
            f'    match "^({alternatives})[.]$"',
            f'    answer "{{{{ .Name }}}} {target["ttlSeconds"]} IN A {target["address"]}"',
            "    rcode NOERROR",
            "    fallthrough",
            "}",
        )
    )


def check(root: Path, show_sets: bool, strict: bool) -> int:
    eligible, exceptions, derived = derive(root)
    current = current_allowlist(root)
    missing = derived - current
    stale = current - derived
    candidate_path = root / CANDIDATE
    artifact_mismatch = candidate_path.is_file() and candidate_path.read_text(encoding="utf-8") != candidate_text(root)
    artifact_missing = not candidate_path.is_file()

    print(
        "DNS_PRIVATE_HOSTNAMES_CHECK="
        + ("PASS" if not missing and not stale else "DRIFT")
        + f" eligible={len(eligible)} exceptions={len(exceptions)}"
        + f" derived={len(derived)} current={len(current)}"
        + f" candidate={'MISSING' if artifact_missing else 'STALE' if artifact_mismatch else 'PASS'}"
    )
    if show_sets:
        print("derived=" + ",".join(sorted(derived)))
        print("current=" + ",".join(sorted(current)))
        print("public_exceptions=" + ",".join(sorted(exceptions)))
    if missing:
        print("missing_from_current=" + ",".join(sorted(missing)))
    if stale:
        print("stale_in_current=" + ",".join(sorted(stale)))
    if exceptions:
        print("exceptions=" + "; ".join(f"{name}: {PUBLIC_EXCEPTIONS[name]}" for name in sorted(exceptions)))
    return 1 if strict and (missing or stale or artifact_mismatch or artifact_missing) else 0


def render(root: Path) -> str:
    document = candidate_document(root)
    return document["resolverConfigFragment"]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--check", action="store_true", help="compare derived names to the checked-in allowlist")
    parser.add_argument("--write-candidate", action="store_true", help="write the deterministic inactive candidate artifact")
    parser.add_argument("--strict", action="store_true", help="exit nonzero when --check reports a set difference")
    parser.add_argument("--show-sets", action="store_true", help="print the full derived/current sets and exceptions")
    args = parser.parse_args(argv)
    try:
        if args.check:
            return check(args.root.resolve(), args.show_sets, args.strict)
        if args.strict and not args.check:
            parser.error("--strict requires --check")
        if args.write_candidate:
            target = args.root.resolve() / CANDIDATE
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(candidate_text(args.root.resolve()), encoding="utf-8")
            print(f"DNS_PRIVATE_HOSTNAMES_CANDIDATE=WRITTEN path={target}")
            return 0
        print(render(args.root.resolve()))
        return 0
    except ContractError as exc:
        print(f"DNS_PRIVATE_HOSTNAMES_CHECK=FAIL reason={exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
