#!/usr/bin/env bash
# Paperless : le compte du proprietaire rejoint le foyer, sans droit d'administration (agent_share).
# Lecture seule : aucun cluster, aucun reseau, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$repo_root/k8s/applications/catalog/paperless"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/paperless-owner.XXXXXX")"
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
auth = django["django.contrib.auth.models"]
users, groups = auth.User.objects, auth.Group.objects
group, owner = MagicMock(), MagicMock()
groups.get_or_create.return_value = (group, False)
users.filter.return_value.first.return_value = owner
module["owner_family"](sender=None)
users.filter.assert_called_once_with(pk=14, is_active=True)
groups.get_or_create.assert_called_once_with(name="famille")
owner.groups.add.assert_called_once_with(group)
users.filter.return_value.update.assert_not_called()
owner.save.assert_not_called()
users.filter.return_value.first.return_value = None
module["owner_family"](sender=None)  # compte absent ou inactif : rien, sans erreur

config = module["AgentShareConfig"]()
config.apps = types.SimpleNamespace(get_app_config=lambda label: label)
config.ready()
connected = [c.args[0] for c in django["django.db.models.signals"].post_migrate.connect.call_args_list]
assert module["owner_family"] in connected, "owner_family is not connected to post_migrate"
assert "owner_admin" not in module, "no code may grant superuser"
assert not any("superuser" in p for p in module["FAMILY_PERMISSIONS"])
PY
echo "PASS paperless-owner-family"
