#!/usr/bin/env bash
# Paperless : seul le compte Authentik du proprietaire devient administrateur (agent_share).
# Lecture seule : aucun cluster, aucun reseau, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$repo_root/k8s/applications/catalog/paperless"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/paperless-admin.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

command -v yq >/dev/null || { echo "ERROR: yq is required" >&2; exit 1; }

yq -r 'select(.metadata.name == "paperless-agent-share") | .data["apps.py"]' \
  "$dir/agent-share.yaml" >"$tmp/apps.py"
owner="$(yq -r 'select(.kind == "Deployment" and .metadata.name == "paperless") | .spec.template.spec.containers[0].env[] | select(.name == "AGENT_SHARE_OWNER_ID") | .value' "$dir/app.yaml")"

AGENT_SHARE_OWNER_ID="$owner" APPS="$tmp/apps.py" python3 -I - <<'PY'
import os, runpy, sys, types
from unittest.mock import MagicMock

django = {name: MagicMock() for name in (
    "django", "django.apps", "django.db", "django.db.models", "django.db.models.signals",
    "django.contrib", "django.contrib.auth", "django.contrib.auth.models")}
django["django.apps"].AppConfig = object
for name in ("agent_share", "agent_share.documents_mail"):
    django[name] = MagicMock()
sys.modules.update(django)

module = runpy.run_path(os.environ["APPS"])
users = django["django.contrib.auth.models"].User.objects
module["owner_admin"](sender=None)
users.filter.assert_called_once_with(pk=14, is_active=True)
users.filter.return_value.update.assert_called_once_with(is_superuser=True, is_staff=True)

config = module["AgentShareConfig"]()
config.apps = types.SimpleNamespace(get_app_config=lambda label: label)
config.ready()
connected = [c.args[0] for c in django["django.db.models.signals"].post_migrate.connect.call_args_list]
assert module["owner_admin"] in connected, "owner_admin is not connected to post_migrate"
assert not any("superuser" in p for p in module["FAMILY_PERMISSIONS"])
PY
echo "PASS paperless-owner-admin"
