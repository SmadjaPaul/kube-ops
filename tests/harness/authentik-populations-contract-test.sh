#!/usr/bin/env bash
# Contract for the simplified Authentik populations and the external OIDC gates.
set -euo pipefail
bp=k8s/infrastructure/auth/authentik/extra/blueprints
fail() { echo "AUTHENTIK_POPULATIONS=FAIL $*" >&2; exit 1; }

python3 - "$bp" <<'PY'
import os, re, sys, yaml

class Loader(yaml.SafeLoader):
    pass

def tag(loader, suffix, node):
    if isinstance(node, yaml.SequenceNode):
        return ["!" + suffix, loader.construct_sequence(node, deep=True)]
    if isinstance(node, yaml.MappingNode):
        return ["!" + suffix, loader.construct_mapping(node, deep=True)]
    return ["!" + suffix, loader.construct_scalar(node)]

Loader.add_multi_constructor("!", tag)
bp = sys.argv[1]

def load(name):
    with open(os.path.join(bp, name), encoding="utf-8") as f:
        return yaml.load(f, Loader=Loader) or {}

def entries(name):
    return load(name).get("entries", [])

def group_ref(ref):
    if isinstance(ref, list) and ref:
        if ref[0] == "!Find":
            return ref[1][1][1]
        if ref[0] == "!KeyOf":
            return ref[1]
    return None

def bindings(name):
    es = entries(name)
    apps = {e.get("id"): (e.get("identifiers") or {}).get("slug")
            for e in es if e.get("model") == "authentik_core.application"}
    # An application that also needs a second rule (mode `all`) lists its populations in one
    # expression policy named `<app>-populations`: read the group names from it.
    populations = {e.get("id"): set(re.findall(r'"([^"]+)"', e["attrs"]["expression"]))
                   for e in es if e.get("model") == "authentik_policies_expression.expressionpolicy"
                   and e["identifiers"]["name"].endswith("-populations")}
    result = {}
    for e in es:
        # A `state: absent` entry removes a binding: it grants nothing.
        if e.get("model") != "authentik_policies.policybinding" or e.get("state") == "absent":
            continue
        ident = e.get("identifiers") or {}
        target = ident.get("target")
        slug = apps.get(target[1]) if isinstance(target, list) and target[0] == "!KeyOf" else None
        policy = ident.get("policy")
        if isinstance(policy, list) and policy[0] == "!KeyOf" and policy[1] in populations:
            result.setdefault(slug, set()).update(populations[policy[1]])
            continue
        result.setdefault(slug, set()).add(group_ref(ident.get("group")))
    return result

groups = entries("groups.yaml")
declared = {e.get("id"): e for e in groups if e.get("model") == "authentik_core.group"}
for population in ("family", "professional", "friends", "local-only"):
    assert population in declared, f"missing population group {population}"
    assert not (declared[population].get("attrs") or {}).get("is_superuser", False), f"{population} must not be superuser"

for e in groups:
    if e.get("model") == "authentik_core.group":
        assert "parent" not in (e.get("attrs") or {}), f"{e['id']}: a declared group must not inherit from a parent group"

family_users = [e for e in groups if e.get("model") == "authentik_core.user" and e.get("state") == "created"]
for user in family_users:
    refs = {group_ref(g) for g in (user.get("attrs") or {}).get("groups", [])}
    assert "family" in refs, f"{user['identifiers']}: declared account must be in family"
    assert "local-only" not in refs, f"{user['identifiers']}: local-only is reserved to Paul and Maureen"

local_group = declared["local-only"].get("attrs") or {}
local_members = {u[1][1][1] for u in local_group.get("users", []) if isinstance(u, list) and u[0] == "!Find"}
assert local_members == {"paul", "maureen"}, f"local-only members must be exactly paul and maureen, got {sorted(local_members)}"

family_flow = entries("flows-invitation-operator.yaml")
local_stage_ref = "family-invitation-group-local-only"
for e in family_flow:
    if e.get("state") == "absent":
        continue
    assert e.get("id") != local_stage_ref and (e.get("identifiers") or {}).get("name") != local_stage_ref, "family invitation must not add local-only"
    assert (e.get("identifiers") or {}).get("stage") != ["!KeyOf", local_stage_ref], "family invitation must not bind the local-only stage"
removed = [e for e in family_flow if e.get("state") == "absent"
           and (e.get("identifiers") or {}).get("name") == local_stage_ref]
assert removed, "the legacy local-only stage must be removed at runtime (state: absent)"

professional_flow = entries("flows-invitation-operator.yaml")
professional_flow_declared = any(e.get("id") == "professional-invitation-flow"
                                 and e.get("model") == "authentik_flows.flow"
                                 and (e.get("identifiers") or {}).get("slug") == "professional-invitation-enrollment"
                                 for e in professional_flow)
professional_group_stage = any(e.get("id") == "professional-invitation-group-professional"
                               and e.get("model") == "authentik_stages_user_write.userwritestage"
                               and group_ref((e.get("attrs") or {}).get("create_users_group")) == "professional"
                               for e in professional_flow)
professional_bindings = [e for e in professional_flow
                         if e.get("model") == "authentik_flows.flowstagebinding"
                         and (e.get("identifiers") or {}).get("target") == ["!KeyOf", "professional-invitation-flow"]]
assert professional_flow_declared and professional_group_stage and professional_bindings, "professional invitation flow is incomplete"
# Only the stages bound to the professional flow count: the same file also holds
# the operator flow (authentik-admins) and the family flow (family).
professional_stage_ids = {(e.get("identifiers") or {}).get("stage")[1] for e in professional_bindings
                          if isinstance((e.get("identifiers") or {}).get("stage"), list)}
professional_write_stages = [e for e in professional_flow
                             if e.get("id") in professional_stage_ids
                             and e.get("model") == "authentik_stages_user_write.userwritestage"]
assert professional_write_stages, "professional flow must bind its user-write stages"
professional_groups = {group_ref((e.get("attrs") or {}).get("create_users_group")) for e in professional_write_stages}
assert "authentik-admins" not in professional_groups, "professional invitation must never grant admin"
assert "local-only" not in professional_groups, "professional invitation must never grant local-only"
assert professional_groups - {None} == {"professional"}, "professional invitation must grant exactly the professional population"

expected = {
    "apps-home-assistant.yaml": ("home-assistant", "local-only"),
    "apps-polyfin.yaml": ("polyfin", "local-only"),
    "apps-immich.yaml": ("immich", "family"),
    "apps-opencode.yaml": ("opencode", "professional"),
    "apps-grist.yaml": ("grist", "professional"),
    "apps-opencloud.yaml": ("opencloud", "professional"),
    "apps-vikunja.yaml": ("vikunja", "professional"),
    "apps-rustical.yaml": ("rustical", "professional"),
}
for filename, (slug, population) in expected.items():
    assert population in bindings(filename).get(slug, set()), f"{filename}: {slug} missing {population} binding"

# Additive migration: legacy bindings stay until a separate ticket removes them.
assert "OpenCode Users" in bindings("apps-opencode.yaml").get("opencode", set()), "legacy OpenCode Users binding must be kept"
assert "Immich Users" in bindings("apps-immich.yaml").get("immich", set()), "legacy Immich Users binding must be kept"
for slug_file in ("apps-opencode.yaml", "apps-backstage.yaml"):
    slug = slug_file[len("apps-"):-len(".yaml")]
    assert "authentik-admins" in bindings(slug_file).get(slug, set()), f"{slug}: operator admin binding must be kept"

# Population exclusions, checked on every application blueprint.
local_only_apps = set()
professional_apps = set()
for fname in sorted(os.listdir(bp)):
    if not (fname.startswith("apps-") and fname.endswith(".yaml")):
        continue
    for slug, groups_bound in bindings(fname).items():
        if "local-only" in groups_bound:
            local_only_apps.add(slug)
        if "professional" in groups_bound:
            professional_apps.add(slug)
            assert slug in ("cloudflare", "vaultwarden", "simplelogin") or "friends" not in groups_bound, f"{slug}: friends must not be bound to a professional application"
assert local_only_apps == {"home-assistant", "polyfin"}, f"local-only must only gate home services, got {sorted(local_only_apps)}"
assert "polyfin" not in professional_apps and "home-assistant" not in professional_apps, "home services must not admit professional"
documented_professional = {"cloudflare", "grist", "opencloud", "opencode", "rustical", "simplelogin", "vaultwarden", "vikunja"}
assert professional_apps == documented_professional, (
    f"professional bindings must match docs/operations/authentik-access-model.md exactly: "
    f"missing={sorted(documented_professional - professional_apps)} extra={sorted(professional_apps - documented_professional)}")

# PRD-231 (Paul, 2026-12-26): the vault admits family, friends, professional and administrators,
# never a service or agent account.
vault = {"family", "friends", "professional", "authentik-admins"}
assert bindings("apps-vaultwarden.yaml").get("vaultwarden") == vault, (
    f"vaultwarden must admit exactly {sorted(vault)}, got {bindings('apps-vaultwarden.yaml').get('vaultwarden')}")
vault_entries = entries("apps-vaultwarden.yaml")
for e in vault_entries:
    fields = {**(e.get("identifiers") or {}), **(e.get("attrs") or {})}
    if e.get("model") == "authentik_policies.policybinding" and e.get("state") != "absent":
        assert fields.get("negate", False) is False and fields.get("enabled", True) is True, (
            f"vaultwarden: binding {group_ref(fields.get('group'))} must be enabled and not negated")
    if e.get("model") == "authentik_core.application":
        assert fields.get("policy_engine_mode") == "any", "vaultwarden: policy_engine_mode must be any"
assert vault_entries[-1] == {"model": "authentik_core.group", "state": "absent", "identifiers": {"name": "coffre"}}, (
    "the former coffre group must be removed last, after the new bindings")
for fname in sorted(f for f in os.listdir(bp) if f.endswith(".yaml")):
    for e in entries(fname):
        attrs = e.get("attrs") or {}
        if e.get("model") == "authentik_core.user" and attrs.get("type") == "service_account":
            assert not vault & {group_ref(g) for g in attrs.get("groups", [])}, f"{fname}: a service account must not reach the vault"

# PRD-236 (Paul, 2027-01-02): SimpleLogin admits the same four groups, never a service or agent account.
alias_groups = {"family", "friends", "professional", "authentik-admins"}
assert bindings("apps-simplelogin.yaml").get("simplelogin") == alias_groups, (
    f"simplelogin must admit exactly {sorted(alias_groups)}, got {bindings('apps-simplelogin.yaml').get('simplelogin')}")
for fname in sorted(f for f in os.listdir(bp) if f.endswith(".yaml")):
    for e in entries(fname):
        attrs = e.get("attrs") or {}
        if e.get("model") == "authentik_core.user" and attrs.get("type") == "service_account":
            assert not alias_groups - {"authentik-admins"} & {group_ref(g) for g in attrs.get("groups", [])}, f"{fname}: a service account must not reach SimpleLogin"

# PLT-1087: Postmill is reserved to its own group and to the operator admins.
postmill = entries("apps-postmill.yaml")
postmill_group = next((e for e in postmill if e.get("id") == "postmill_group"), {})
assert postmill_group.get("model") == "authentik_core.group" and postmill_group.get("state", "present") == "present", "postmill group must be declared"
assert postmill_group.get("identifiers") == {"name": "postmill"}, "postmill group name changed"
assert postmill_group.get("attrs") == {"name": "postmill", "is_superuser": False}, (
    "postmill group: no superuser, no parent, and no `users` list (members are managed in Authentik)")
assert bindings("apps-postmill.yaml").get("postmill") == {"postmill_group", "authentik-admins"}, (
    f"postmill must admit only postmill and authentik-admins, got {bindings('apps-postmill.yaml').get('postmill')}")
# Dropping an entry keeps the binding in Authentik: the former one must be removed explicitly.
assert any(e.get("model") == "authentik_policies.policybinding" and e.get("state") == "absent"
           and (e.get("identifiers") or {}).get("target") == ["!KeyOf", "postmill_application"]
           and group_ref((e.get("identifiers") or {}).get("group")) == "professional"
           for e in postmill), "the former professional binding of postmill must stay state: absent"

# « Mes fichiers »: `family` for the client and for the token exchange, no agreement group. The former bindings are
# removed explicitly, after the new ones.
for filename, slug, app_id in (("apps-mcp-gateway.yaml", "mcp-fichiers", "mcp_fichiers_application"),
                               ("apps-agent-fichiers.yaml", "mcp-fichiers-echange", "agent_fichiers_echange_app")):
    assert bindings(filename).get(slug) == {"family"}, f"{slug} must admit only family, got {bindings(filename).get(slug)}"
    links = [(e.get("state", "present"), group_ref(e["identifiers"].get("group"))) for e in entries(filename)
             if e.get("model") == "authentik_policies.policybinding" and e["identifiers"].get("target") == ["!KeyOf", app_id]]
    former = "mcp_fichiers_lecteurs" if slug == "mcp-fichiers" else "agent-fichiers"
    assert links == [("present", "family"), ("absent", former)], f"{slug}: family then former binding absent, got {links}"

# PLT-731: the technical portal is reserved to the operator admins.
assert bindings("apps-backstage.yaml").get("backstage") == {"authentik-admins"}, (
    f"backstage must admit only authentik-admins, got {bindings('apps-backstage.yaml').get('backstage')}")
assert any(e.get("model") == "authentik_policies.policybinding" and e.get("state") == "absent"
           and (e.get("identifiers") or {}).get("target") == ["!KeyOf", "backstage_application"]
           and group_ref((e.get("identifiers") or {}).get("group")) == "professional"
           for e in entries("apps-backstage.yaml")), "the former professional binding of backstage must stay state: absent"

tile = [e for e in entries("apps-cloudflare.yaml")
        if e.get("model") == "authentik_core.application" and e["identifiers"]["slug"] == "cloudflare"]
if len(tile) != 1 or tile[0]["attrs"].get("meta_hide") is not True:
    raise SystemExit("cloudflare: the Access identity provider must stay hidden from the dashboard")
cloudflare = bindings("apps-cloudflare.yaml").get("cloudflare", set())
assert "professional" in cloudflare, "Cloudflare Access must admit professional users"
assert "local-only" not in cloudflare, "local-only must not be admitted by the external Cloudflare Access IdP"

scopes = open(os.path.join(bp, "oauth-scopes.yaml"), encoding="utf-8").read()
assert "ak_groups" not in scopes, "deprecated request.user.ak_groups API remains"
assert scopes.count("request.user.all_groups()") >= 4, "group and role claims must include inherited groups"
assert 'is_authentik_admin = "authentik-admins" in group_names' in scopes, "Django admin role must use the canonical admin group"
assert 'name="authentik Admins"' not in scopes, "legacy mismatched admin group name remains"

# No bootstrap administrator exposed (PLT-59).
bootstrap_token = [e for e in groups if e.get("model") == "authentik_core.token" and (e.get("identifiers") or {}).get("identifier") == "authentik-bootstrap-token"]
assert bootstrap_token and bootstrap_token[0].get("state") == "absent", "the permanent bootstrap API token must be removed"
secrets_yml = open(os.path.join(bp, "..", "secrets.yml"), encoding="utf-8").read()
assert "secretKey: AUTHENTIK_BOOTSTRAP" not in secrets_yml, "AUTHENTIK_BOOTSTRAP_* must not be injected into the pods"

authn = open(os.path.join(bp, "authentication.yaml"), encoding="utf-8").read()
assert "not_configured_action: skip" in authn, "MFA behavior must remain explicit until conditional enforcement is qualified"
assert "webauthn" in authn and "totp" in authn, "supported MFA device classes missing"

def assert_oidc(filename, provider_id, required_uri):
    es = entries(filename)
    provider = next(e for e in es if e.get("id") == provider_id)
    attrs = provider.get("attrs") or {}
    assert provider.get("model") == "authentik_providers_oauth2.oauth2provider", filename
    assert attrs.get("client_type") == "confidential", filename
    assert "authorization_code" in (attrs.get("grant_types") or []), filename
    assert attrs.get("client_id"), filename
    assert isinstance(attrs.get("client_secret"), list) and attrs["client_secret"][0] == "!Env", filename
    assert attrs.get("sub_mode") == "hashed_user_id", filename
    uris = attrs.get("redirect_uris") or []
    assert any(u.get("url") == required_uri and u.get("matching_mode") == "strict" for u in uris), filename
    assert any(isinstance(m, list) and m[0] == "!Find" and m[1][1][1] == "openid"
               for m in attrs.get("property_mappings", [])), filename

assert_oidc("apps-cloudflare.yaml", "cloudflare_provider", "https://smadja.cloudflareaccess.com/cdn-cgi/access/callback")
assert_oidc("apps-home-assistant.yaml", "provider-homeassistant", "https://hassio.smadja.dev/auth/openid/callback")
assert_oidc("apps-polyfin.yaml", "polyfin_provider", "https://tv.smadja.dev/admin/api/provider/callback")
# PLT-939: media.smadja.dev is retired. Polyfin keeps exactly one callback.
polyfin_uris = [u.get("url") for u in ((next(e for e in entries("apps-polyfin.yaml") if e.get("id") == "polyfin_provider").get("attrs") or {}).get("redirect_uris") or [])]
assert polyfin_uris == ["https://tv.smadja.dev/admin/api/provider/callback"], f"unexpected Polyfin redirect URIs: {polyfin_uris}"
print("AUTHENTIK_POPULATIONS=PASS STATIC")
PY
