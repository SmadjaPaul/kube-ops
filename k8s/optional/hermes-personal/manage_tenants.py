#!/usr/bin/env python3
"""Fail-closed GitOps tenant registry; no PII or credentials in the repository.

Staged only: operator approval, per-tenant Authentik application binding and a
tenant-specific Agentgateway key exposed through External Secrets are required
before the generated ApplicationSet is admitted to Argo CD.
"""
import argparse
import hashlib
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent
REGISTRY = ROOT / "tenants.json"
TEMPLATE = ROOT / "applicationset.template.json"
MIGRATION_SCRIPT = ROOT / "migrate_home.py"
GENERATED = ROOT.parents[1] / "bootstrap" / "argocd-root" / "hermes-personal-tenants-applicationset.yaml"
AGENTGATEWAY_CONFIG = ROOT.parents[2] / "k8s" / "applications" / "platform" / "agentgateway" / "resources.yaml"
ID = re.compile(r"^t-[a-z0-9]{4,18}$")
MAX_TENANTS = 30
DEFAULT_DAILY_TOKEN_BUDGET = 5_000_000
MAX_DAILY_TOKEN_BUDGET = 1_000_000_000


def validate_budget(value):
    if type(value) is not int or not 1 <= value <= MAX_DAILY_TOKEN_BUDGET:
        raise ValueError(f"Daily token budget must be an integer from 1 to {MAX_DAILY_TOKEN_BUDGET}")
    return value


def validate_registry(rows):
    if not isinstance(rows, list) or len(rows) > MAX_TENANTS:
        raise ValueError("Tenant list must contain 0 to 30 entries")
    seen = set()
    for row in rows:
        if not isinstance(row, dict) or set(row) != {"id", "dailyTokenBudget"}:
            raise ValueError("Each tenant requires only an opaque id and dailyTokenBudget; never store PII or credentials")
        tenant_id = row["id"]
        if not isinstance(tenant_id, str) or not ID.fullmatch(tenant_id):
            raise ValueError("Tenant id must match t-[a-z0-9]{4,18}")
        validate_budget(row["dailyTokenBudget"])
        if tenant_id in seen:
            raise ValueError("Duplicate tenant")
        seen.add(tenant_id)
    if [r["id"] for r in rows] != sorted(seen):
        raise ValueError("Registry must be deterministically sorted")
    return rows


def load_registry():
    return validate_registry(json.loads(REGISTRY.read_text()))


def rendered(rows):
    rows = validate_registry(rows)
    document = json.loads(TEMPLATE.read_text())
    values = document["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
    resources = values["extraResources"]

    def unique_config_map(name):
        matches = [
            resource for resource in resources
            if resource.get("kind") == "ConfigMap" and resource.get("metadata", {}).get("name") == name
        ]
        if len(matches) != 1:
            raise ValueError(f"Expected exactly one {name} ConfigMap in ApplicationSet template; found {len(matches)}")
        return matches[0]

    migration_config = unique_config_map("hermes-home-migration")
    migration_config["data"]["migrate_home.py"] = MIGRATION_SCRIPT.read_text()
    managed_config = unique_config_map("hermes-managed-config")

    def tenant_template(value, replacements):
        if isinstance(value, dict):
            return {key: tenant_template(item, replacements) for key, item in value.items()}
        if isinstance(value, list):
            return [tenant_template(item, replacements) for item in value]
        if isinstance(value, str):
            for old, new in replacements.items():
                value = value.replace(old, new)
        return value

    elements = []
    for row in rows:
        tenant_suffix = row["id"].upper().replace("-", "")
        secret_name = f"llm-hermes-{row['id']}"
        secret_property = f"HERMES_PERSONAL_{tenant_suffix}_AGENTGATEWAY_KEY"
        replacements = {
            "{{ .id }}": row["id"],
            "{{ .agentgatewaySecretName }}": secret_name,
            "{{ .agentgatewaySecretProperty }}": secret_property,
        }
        elements.append({
            **row,
            "agentgatewaySecretName": secret_name,
            "agentgatewaySecretProperty": secret_property,
            "managedConfigChecksum": configmap_checksum(
                tenant_template(managed_config["data"], replacements)),
        })
    document["spec"]["generators"][0]["list"]["elements"] = elements
    checksums = values.setdefault("podAnnotations", {})
    checksums["checksum/hermes-managed-config"] = "{{ .managedConfigChecksum }}"
    checksums["checksum/hermes-home-migration"] = configmap_checksum(migration_config["data"])
    return json.dumps(document, ensure_ascii=False, indent=2) + "\n"


def configmap_checksum(data):
    """Hash the rendered ConfigMap key/value bytes in a stable order."""
    digest = hashlib.sha256()
    for key, value in sorted(data.items()):
        if not isinstance(key, str) or not isinstance(value, str):
            raise ValueError("ConfigMap data keys and values must be strings")
        digest.update(key.encode("utf-8"))
        digest.update(b"\0")
        digest.update(value.encode("utf-8"))
        digest.update(b"\0")
    return digest.hexdigest()


def agentgateway_budgets_consistent(rows, source=None):
    text = AGENTGATEWAY_CONFIG.read_text() if source is None else source
    updated = text
    for row in rows:
        budget_name = f"hermes-personal-{row['id']}-daily-tokens"
        pattern = re.compile(
            rf"(?P<prefix>name:\s*{re.escape(budget_name)}\s*\n\s+limit:\s*\n\s+unit:\s*Tokens\s*\n\s+amount:\s*)\d+",
            re.MULTILINE,
        )
        updated, count = pattern.subn(lambda match: match.group("prefix") + str(row["dailyTokenBudget"]), updated)
        if count != 1:
            raise ValueError(f"Expected exactly one Agentgateway token budget for {row['id']}; found {count}")
    return updated


def write_generated(rows):
    GENERATED.write_text(rendered(rows))
    AGENTGATEWAY_CONFIG.write_text(agentgateway_budgets_consistent(rows))


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    enroll = sub.add_parser("enroll", help="Stage a reviewed tenant; never accepts credentials")
    enroll.add_argument("tenant_id")
    enroll.add_argument("--daily-token-budget", type=int, default=DEFAULT_DAILY_TOKEN_BUDGET)
    budget = sub.add_parser("budget", help="Set a tenant's blocking rolling-24h token cap")
    budget.add_argument("tenant_id")
    budget.add_argument("daily_token_budget", type=int)
    sub.add_parser("validate")
    args = parser.parse_args()
    rows = load_registry()
    if args.cmd == "enroll":
        if not ID.fullmatch(args.tenant_id):
            parser.error("Use an opaque id like t-a1234 (no name or email)")
        if args.tenant_id in {r["id"] for r in rows}:
            parser.error("Tenant already registered")
        if len(rows) >= MAX_TENANTS:
            parser.error("30 tenant cap reached")
        try:
            validate_budget(args.daily_token_budget)
        except ValueError as error:
            parser.error(str(error))
        rows.append({"id": args.tenant_id, "dailyTokenBudget": args.daily_token_budget})
        rows.sort(key=lambda r: r["id"])
    elif args.cmd == "budget":
        if args.tenant_id not in {r["id"] for r in rows}:
            parser.error("Tenant is not registered")
        try:
            validate_budget(args.daily_token_budget)
        except ValueError as error:
            parser.error(str(error))
        for row in rows:
            if row["id"] == args.tenant_id:
                row["dailyTokenBudget"] = args.daily_token_budget
                break
    if args.cmd in {"enroll", "budget"}:
        try:
            agentgateway_budgets_consistent(rows)
        except ValueError as error:
            parser.error(str(error))
        REGISTRY.write_text(json.dumps(rows, indent=2) + "\n")
    output = rendered(rows)
    if args.cmd == "validate":
        if not GENERATED.exists() or GENERATED.read_text() != output:
            parser.error("hermes-personal-tenants-applicationset.yaml is stale; regenerate via enroll or budget")
        try:
            updated_config = agentgateway_budgets_consistent(rows)
        except ValueError as error:
            parser.error(str(error))
        if updated_config != AGENTGATEWAY_CONFIG.read_text():
            parser.error("Agentgateway tenant budgets are stale; regenerate via enroll or budget")
        print("Tenant registry and generated ApplicationSet are consistent")
    elif args.cmd == "budget":
        write_generated(rows)
        print("Updated tenant token budget and generated Agentgateway configuration")
    else:
        write_generated(rows)
        print("Staged; obtain user approval, Authentik-only app binding and ESO before admission.")


if __name__ == "__main__":
    main()
