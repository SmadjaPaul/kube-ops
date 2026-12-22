"""PLT-1022 : objets temporaires de la preuve d'isolation. Appele par le .sh du meme nom.

Usage : <stage active|retired> <dossier des JSON produits par le .sh>
"""

import json
import sys
from pathlib import Path

PROOF = "authentik_providers_oauth2.oauth2provider"
CLIENTS = ("orilue-api", "orilue-proof-other", "orilue-proof-agent")
GROUP = "orilue-proof"
MAPPING = "Orilue proof: orilue.read"
ISSUER = "https://auth.smadja.dev/application/o/orilue-api/"
ROLES = ("orilue_owner", "orilue_runtime", "orilue_ingestion", "orilue_api")
# La seule liste : ce que l'activation cree est ce que le retrait doit supprimer.
OBJECTS = {
    ("authentik_core.group", "name", GROUP),
    ("authentik_core.user", "username", "orilue-proof-alice"),
    ("authentik_core.user", "username", "orilue-proof-bob"),
    ("authentik_core.user", "username", "orilue-proof-agent"),
    ("authentik_providers_oauth2.scopemapping", "name", MAPPING),
    *((PROOF, "name", f"k8s.smadja.dev/platform/{client}") for client in CLIENTS),
    *(("authentik_core.application", "slug", client) for client in CLIENTS),
}
BINDING = "authentik_policies.policybinding"
FORBIDDEN_KINDS = {
    "Service", "Ingress", "HTTPRoute", "GRPCRoute", "TCPRoute", "TLSRoute", "UDPRoute", "DNSEndpoint",
}


def key(entry):
    ((field, value),) = entry["identifiers"].items()
    return entry["model"], field, value


def absent(entries):
    return {key(e) for e in entries if e.get("state") == "absent" and e["model"] != BINDING}


def not_removed(proof, retired):
    """Objects of the activation that no file declares absent."""
    return sorted(OBJECTS - absent(proof) - absent(retired))


def evaluate(expression, client, member, variant):
    """The expression of the scope mapping, run as Authentik runs it: the body of a function."""

    class Request:
        user = "someone"

        class http_request:  # noqa: N801
            POST = {"orilue_proof_variant": variant} if variant else {}

    class Provider:
        client_id = client

    class Agent:
        uid = "agent-uid"

    scope = {
        "request": Request,
        "provider": Provider,
        "ak_is_group_member": lambda user, name: member and name == GROUP,
        "ak_user_by": lambda username: Agent if username == "orilue-proof-agent" else None,
    }
    body = "".join(f"    {line}\n" for line in expression.splitlines())
    exec(f"def expression():\n{body}", scope)  # noqa: S102
    return scope["expression"]()


def check_mapping(expression, fail):
    fixed = {"aud": "orilue-api", "iss": ISSUER}
    act = {"act": {"sub": "agent-uid"}}
    variants = ("", "wrong-audience", "wrong-issuer", "without-act", "long-lived", "x\" or 1")
    for client in (*CLIENTS, "another-app"):
        for variant in variants:
            if evaluate(expression, client, False, variant) != {}:
                fail(f"a non member gets claims: {client} {variant}")
    for variant in variants:
        found = evaluate(expression, "orilue-api", True, variant)
        expected = {
            "wrong-audience": {"aud": "orilue-proof-wrong-audience"},
            "wrong-issuer": {"iss": "https://orilue-proof.invalid/"},
        }.get(variant, {})
        if found != expected:
            fail(f"orilue-api {variant}: {found}")
        if evaluate(expression, "orilue-proof-other", True, variant) != fixed:
            fail(f"orilue-proof-other {variant}")
        if evaluate(expression, "another-app", True, variant) != {}:
            fail(f"another application gets claims: {variant}")
        found = evaluate(expression, "orilue-proof-agent", True, variant)
        lifetime = found.pop("exp", None)
        if found != (fixed if variant == "without-act" else fixed | act):
            fail(f"orilue-proof-agent {variant}: {found}")
        if (lifetime is not None) != (variant == "long-lived"):
            fail(f"orilue-proof-agent {variant}: exp")


def main(stage, folder):
    errors = []
    load = lambda name: json.loads((Path(folder) / name).read_text())  # noqa: E731
    proof = load("proof.json")["entries"]
    retired = load("retired.json")["entries"]
    app = load("app.json")
    roles = {role["name"]: role for role in load("roles.json")}

    # Le controle de retrait refuse un oubli : contre-exemple joue a chaque stade.
    complete = [
        {"model": model, "identifiers": {field: value}, "state": "absent"}
        for model, field, value in sorted(OBJECTS)
    ]
    if not_removed(complete, []) or len(not_removed(complete[1:], [])) != 1:
        errors.append("self-test of the removal check")

    kinds = {document["kind"] for document in app if document}
    if kinds & FORBIDDEN_KINDS:
        errors.append(f"a route or a Service exists: {sorted(kinds & FORBIDDEN_KINDS)}")
    jobs = [d for d in app if d and d["kind"] == "CronJob"]
    if len(jobs) != 1 or jobs[0]["spec"].get("suspend") is not True:
        errors.append("the pipeline CronJob must stay suspended")
    deployments = [d for d in app if d and d["kind"] == "Deployment"]

    if stage == "active":
        declared = [e for e in proof if e["model"] != BINDING]
        found = {key(e) for e in declared}
        if found != OBJECTS or len(declared) != len(OBJECTS):
            errors.append(f"blueprint and list differ: {sorted(found ^ OBJECTS)}")
        if any(e.get("state", "present") != "present" for e in proof):
            errors.append("an entry is not present")
        bindings = [e for e in proof if e["model"] == BINDING]
        groups = [e["identifiers"].get("group") for e in bindings]
        if groups != ["orilue_proof_group"] * len(CLIENTS):
            errors.append(f"bindings must name the fictive group only: {groups}")
        providers = [e["attrs"] for e in proof if e["model"] == PROOF]
        for attrs in providers:
            if not (
                attrs["client_id"] in CLIENTS
                and attrs["client_type"] == "public"
                and "client_secret" not in attrs
                and attrs["grant_types"] == ["authorization_code"]
                and attrs["access_token_validity"] == "minutes=5"
                and attrs["sub_mode"] == "hashed_user_id"
                and attrs["issuer_mode"] == "per_provider"
                and [u["url"] for u in attrs["redirect_uris"]] == ["http://127.0.0.1:8459/callback"]
            ):
                errors.append(f"provider {attrs.get('client_id')}")
        if any("password" in e.get("attrs", {}) for e in proof):
            errors.append("a password in Git")
        mappings = [e for e in proof if e["model"].endswith("scopemapping")]
        check_mapping(mappings[0]["attrs"]["expression"], errors.append)
        if len(deployments) != 1 or deployments[0]["spec"]["replicas"] != 1:
            errors.append("the API must have one replica")
        else:
            env = {
                e["name"]: e.get("value")
                for e in deployments[0]["spec"]["template"]["spec"]["containers"][0]["env"]
            }
            if env.get("ORILUE_OIDC_DELEGATED_PARTIES") != "orilue-proof-agent":
                errors.append("ORILUE_OIDC_DELEGATED_PARTIES")
        for name in ROLES:
            if roles.get(name, {}).get("ensure") != "present":
                errors.append(f"role {name} must be present")
        if roles.get("orilue_api", {}).get("inRoles") != ["orilue_runtime"]:
            errors.append("orilue_api must be a member of orilue_runtime only")
    elif stage == "retired":
        missing = not_removed(proof, retired)
        if missing:
            errors.append(f"not declared absent: {missing}")
        if any(e.get("state") != "absent" for e in proof):
            errors.append("the proof blueprint still declares an object")
        if deployments:
            errors.append("the API is still imported")
        for name in ROLES:
            if roles.get(name, {}).get("ensure") != "absent":
                errors.append(f"role {name} must be declared absent")
    else:
        errors.append(f"unknown stage: {stage}")

    for name, role in roles.items():
        if name in ROLES and any(role.get(f) for f in ("superuser", "createdb", "createrole", "bypassrls")):
            errors.append(f"role {name} is privileged")
    for error in errors:
        print(f"VIOLATION {error}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
