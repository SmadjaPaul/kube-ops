#!/usr/bin/env bash
# Contrat de l'espace Fichiers (OpenCloud), socle : comptes et programme de sauvegarde.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
bp="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-opencloud.yaml"

eq() { # libellé, attendu, obtenu
  if [ "$2" != "$3" ]; then echo "FAIL $1: attendu [$2], obtenu [$3]" >&2; exit 1; fi
}
q() { yq -N -r "$1" "$2" | sort -u | paste -sd' ' -; }

# Authentik : population ET PKCE. Tuile masquée jusqu'à l'ouverture : elle ne double pas la précédente.
eq 'tuile' blank://blank "$(yq -r '.entries[] | select(.model == "authentik_core.application") | .attrs.meta_launch_url' "$bp")"
provider='.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs'
eq 'client' 'opencloud public hashed_user_id' "$(yq -r "$provider | .client_id + \" \" + .client_type + \" \" + .sub_mode" "$bp")"
eq 'redirections' 'http://127\.0\.0\.1:[0-9]+=regex https://fichiers.smadja.dev/=strict https://fichiers.smadja.dev/oidc-callback.html=strict https://fichiers.smadja.dev/oidc-silent-redirect.html=strict oc://android.opencloud.eu=strict oc://ios.opencloud.eu=strict' \
  "$(q "$provider | .redirect_uris[] | .url + \"=\" + .matching_mode" "$bp")"
eq 'toutes les règles' all "$(yq -r '.entries[] | select(.model == "authentik_core.application") | .attrs.policy_engine_mode' "$bp")"
eq 'règles liées' 'opencloud_pkce opencloud_populations' "$(q '.entries[] | select(.model == "authentik_policies.policybinding") | .identifiers.policy' "$bp")"
for regle in opencloud-pkce opencloud-populations; do
  yq -r ".entries[] | select(.identifiers.name == \"$regle\") | .attrs.expression" "$bp" >"$tmp/$regle.py"
done
python3 -I - "$tmp" <<'PY'
import pathlib, sys, textwrap
from types import SimpleNamespace as N

def regle(nom):
    portee = {"ak_is_group_member": lambda u, name: name in u.groupes}
    corps = pathlib.Path(sys.argv[1], nom + ".py").read_text()
    exec("def f(request):\n" + textwrap.indent(corps, "    "), portee)
    return lambda groupes=(), **c: portee["f"](N(user=N(groupes=groupes), context=c))

pkce, pop = regle("opencloud-pkce"), regle("opencloud-populations")
code = {"oauth_response_type": "code"}
assert pkce() is True
assert pkce(**code, oauth_code_challenge="x", oauth_code_challenge_method="S256") is True
assert not pkce(**code, oauth_code_challenge=None, oauth_code_challenge_method="S256")
assert not pkce(**code, oauth_code_challenge="x", oauth_code_challenge_method="plain")
for groupe, admis in {"family": 1, "professional": 1, "authentik-admins": 1, "friends": 0, "agent-ops": 0}.items():
    assert pop([groupe]) == bool(admis), groupe
PY

python3 -I "$repo/tests/harness/opencloud_sauvegarde_test.py" >"$tmp/py.log" 2>&1 || { cat "$tmp/py.log" >&2; exit 1; }
echo 'OPENCLOUD_CONTRACT=PASS'
