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
SCOPEMAPPING = "authentik_providers_oauth2.scopemapping"
APPLICATION_IDS = {
    "orilue-api": ("orilue_api", "Orilue API"),
    "orilue-proof-other": ("orilue_other", "Orilue preuve, autre client"),
    "orilue-proof-agent": ("orilue_agent", "Orilue preuve, client agent"),
}
# Entrees des seuls ports ouverts : la sonde du noeud pour l'API, rien pour le pipeline.
PIPELINE_INGRESS = [{}]
API_INGRESS = [{"fromEntities": ["host"], "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}]}]
FORBIDDEN_KINDS = {
    "NetworkPolicy", "Service", "Ingress", "HTTPRoute", "GRPCRoute", "TCPRoute", "TLSRoute", "UDPRoute", "DNSEndpoint",
}


def key(entry):
    ((field, value),) = entry["identifiers"].items()
    return entry["model"], field, value


def absent(entries):
    return {key(e) for e in entries if e.get("state") == "absent" and e["model"] != BINDING}


def not_removed(proof, retired):
    """Objects of the activation that no file declares absent."""
    return sorted(OBJECTS - absent(proof) - absent(retired))


def user(username, name, **attrs):
    return {
        "model": "authentik_core.user",
        "identifiers": {"username": username},
        "attrs": {"name": name, **attrs, "path": "users/orilue-proof"},
    }


def expected_blueprint():
    """Le blueprint entier, hors expression du mapping : tout ecart est refuse."""
    member = {"type": "external", "groups": ["orilue_proof_group"]}
    entries = [
        {
            "id": "orilue_proof_group",
            "model": "authentik_core.group",
            "identifiers": {"name": GROUP},
            "attrs": {"is_superuser": False},
        },
        user("orilue-proof-alice", "Orilue proof Alice (fictive)", **member),
        user("orilue-proof-bob", "Orilue proof Bob (fictif)", **member),
        user("orilue-proof-agent", "Orilue proof agent (fictif)", type="service_account", is_active=False),
        {
            "id": "orilue_proof_read_scope",
            "model": SCOPEMAPPING,
            "identifiers": {"name": MAPPING},
            "attrs": {"name": MAPPING, "scope_name": "orilue.read"},
        },
    ]
    flow = "authentik_flows.flow"
    for client, (prefix, title) in APPLICATION_IDS.items():
        entries.append({
            "id": f"{prefix}_provider",
            "model": PROOF,
            "identifiers": {"name": f"k8s.smadja.dev/platform/{client}"},
            "attrs": {
                "authorization_flow": [flow, ["slug", "default-provider-authorization-implicit-consent"]],
                "invalidation_flow": [flow, ["slug", "default-provider-invalidation-flow"]],
                "signing_key": [
                    "authentik_crypto.certificatekeypair",
                    ["name", "authentik Self-signed Certificate"],
                ],
                "client_type": "public",
                "client_id": client,
                "grant_types": ["authorization_code"],
                "redirect_uris": [{"url": "http://127.0.0.1:8459/callback", "matching_mode": "strict"}],
                "issuer_mode": "per_provider",
                "sub_mode": "hashed_user_id",
                "access_token_validity": "minutes=5",
                "property_mappings": [
                    [SCOPEMAPPING, ["scope_name", "openid"]],
                    "orilue_proof_read_scope",
                ],
            },
        })
        entries.append({
            "id": f"{prefix}_application",
            "model": "authentik_core.application",
            "identifiers": {"slug": client},
            "attrs": {
                "name": title,
                "group": "Platform",
                "provider": f"{prefix}_provider",
                "policy_engine_mode": "any",
            },
        })
        # Meme fichier que l'application : Authentik l'applique en une transaction, donc
        # l'application n'existe jamais sans sa liaison.
        entries.append({
            "model": BINDING,
            "identifiers": {"target": f"{prefix}_application", "group": "orilue_proof_group"},
            "attrs": {"order": 10},
        })
    return entries


def without_code(entry):
    if entry.get("model") != SCOPEMAPPING:
        return entry
    attrs = {k: v for k, v in entry["attrs"].items() if k not in ("expression", "description")}
    return {**entry, "attrs": attrs}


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

    policies = {
        d["metadata"]["name"]: d["spec"].get("ingress")
        for d in app
        if d and d["kind"] == "CiliumNetworkPolicy" and "specs" not in d
    }
    opened = {"orilue-app": PIPELINE_INGRESS} | ({"orilue-api": API_INGRESS} if stage == "active" else {})
    if policies != opened or len([d for d in app if d and d["kind"] == "CiliumNetworkPolicy"]) != len(opened):
        errors.append(f"unexpected ingress: {policies}")

    if stage == "active":
        declared = [e for e in proof if e["model"] != BINDING]
        found = {key(e) for e in declared}
        if found != OBJECTS or len(declared) != len(OBJECTS):
            errors.append(f"blueprint and list differ: {sorted(found ^ OBJECTS)}")
        actual, expected = [without_code(e) for e in proof], expected_blueprint()
        if actual != expected:
            differ = [e for e in actual if e not in expected] or [e for e in expected if e not in actual]
            errors.append(f"blueprint differs from the expected one: {differ[:2] or 'order'}")
        mappings = [e for e in proof if e["model"].endswith("scopemapping")]
        check_mapping(mappings[0]["attrs"]["expression"], errors.append)
        if len(deployments) != 1 or deployments[0]["spec"]["replicas"] != 1:
            errors.append("the API must have one replica")
        else:
            env = {
                e["name"]: e.get("value")
                for e in deployments[0]["spec"]["template"]["spec"]["containers"][0]["env"]
            }
            settings = {
                "ORILUE_OIDC_ISSUER": ISSUER,
                "ORILUE_OIDC_JWKS_URL": f"{ISSUER}jwks/",
                "ORILUE_OIDC_AUDIENCE": "orilue-api",
                "ORILUE_OIDC_AUTHORIZED_PARTIES": "orilue-api",
                "ORILUE_OIDC_DELEGATED_PARTIES": "orilue-proof-agent",
                "ORILUE_READ_SCOPE": "orilue.read",
            }
            for name, value in settings.items():
                if env.get(name) != value:
                    errors.append(name)
        for name in ROLES:
            if roles.get(name, {}).get("ensure") != "present":
                errors.append(f"role {name} must be present")
        if roles.get("orilue_api", {}).get("inRoles") != ["orilue_runtime"]:
            errors.append("orilue_api must be a member of orilue_runtime only")
    elif stage == "retired":
        missing = not_removed(proof, retired)
        if missing:
            errors.append(f"not declared absent: {missing}")
        # Le groupe porte les liaisons : les applications partent avant lui.
        first = {
            "model": "authentik_blueprints.metaapplyblueprint",
            "attrs": {"identifiers": {"name": "Apps - Retired"}, "required": True},
        }
        if proof[:1] != [first]:
            errors.append("the first entry must apply « Apps - Retired »")
        if load("retired.json")["metadata"]["name"] != "Apps - Retired":
            errors.append("apps-retired.yaml changed its name")
        if any(e.get("state") != "absent" for e in proof[1:]):
            errors.append("the proof blueprint still declares an object")
        guard = ["NOR", ["authentik_policies.policybinding", ["group__name", GROUP]]]
        for entry in proof[1:]:
            expected = [guard] if entry["model"] == "authentik_core.group" else None
            if entry.get("conditions") != expected:
                errors.append(f"conditions of {entry['model']}")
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
