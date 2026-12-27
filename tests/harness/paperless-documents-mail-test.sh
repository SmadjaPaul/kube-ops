#!/usr/bin/env bash
# Paperless : une règle de courriel par personne, filtrée sur son alias et lui appartenant ;
# purge à 30 jours de la seule boîte documents@ (agent-share.yaml).
# Lecture seule : aucun cluster, aucun reseau, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$repo_root/k8s/applications/catalog/paperless"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/paperless-documents.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

command -v yq >/dev/null || { echo "ERROR: yq is required" >&2; exit 1; }

for key in documents_mail purge_documents_mail; do
  yq -r "select(.metadata.name == \"paperless-agent-share\") | .data[\"$key.py\"]" \
    "$dir/agent-share.yaml" >"$tmp/$key.py"
done
users="$(yq -r 'select(.kind == "Deployment" and .metadata.name == "paperless") | .spec.template.spec.containers[0].env[] | select(.name == "DOCUMENTS_USERS") | .value' "$dir/app.yaml")"

DOCUMENTS_USERS="$users" SOURCES="$tmp" python3 -I - <<'PY'
import datetime, os, runpy, sys
from unittest.mock import MagicMock

names = ("django", "django.db", "django.db.models", "django.db.models.signals", "django.contrib",
         "django.contrib.auth", "django.contrib.auth.models", "documents", "documents.models",
         "paperless_mail", "paperless_mail.models")
mods = {name: MagicMock() for name in names}
sys.modules.update(mods)

User = mods["django.contrib.auth.models"].User
Account = mods["paperless_mail.models"].MailAccount
Rule = mods["paperless_mail.models"].MailRule
accounts = {"paul": 14, "maureen": 20, "corinne.smadja": 21}

def users_filter(**kwargs):
    pk = kwargs.get("pk", accounts.get(kwargs.get("username")))
    found = MagicMock(pk=pk) if pk else None
    query = MagicMock()
    query.first.return_value = found
    query.exclude.return_value.first.return_value = found
    return query

User.objects.filter.side_effect = users_filter
Account.objects.update_or_create.return_value = (MagicMock(), True)
rules = {}

def rule(account, name, defaults):
    rules[name] = defaults
    made = MagicMock()
    made.name = name
    return made, True

Rule.objects.update_or_create.side_effect = rule
provision = runpy.run_path(os.environ["SOURCES"] + "/documents_mail.py")["provision"]

os.environ.pop("DOCUMENTS_IMAP_USER", None)
provision()
assert not Account.objects.update_or_create.called, "no credential must do nothing"

os.environ.update(DOCUMENTS_IMAP_USER="documents@example.test", DOCUMENTS_IMAP_PASSWORD="x",
                  AGENT_SHARE_OWNER_ID="14", DOCUMENTS_ADMIN_PERSON="paul")
provision()
assert sorted(rules) == ["document-corinne", "document-maureen", "document-paul"], sorted(rules)
for name, rule_ in rules.items():
    assert rule_["filter_to"] == name + "@example.test", rule_["filter_to"]
    assert rule_["folder"] == "INBOX" and rule_["assign_owner_from_rule"]
assert rules["document-paul"]["owner"].pk == 14
assert rules["document-corinne"]["owner"].pk == 21
assert rules["document-maureen"]["owner"].pk == 20

purge = runpy.run_path(os.environ["SOURCES"] + "/purge_documents_mail.py")

class Client:
    def __init__(self):
        self.calls = []
    def list(self):
        return "OK", [b'(\\HasNoChildren) "/" INBOX', b'(\\Noselect) "/" "Parent"', b'(\\Trash) "/" "Trash"']
    def select(self, folder):
        self.calls.append(("select", folder))
        return "OK", [b"1"]
    def search(self, charset, *criteria):
        self.calls.append(("search", *criteria))
        return "OK", [b"1 2"]
    def store(self, ids, command, flags):
        self.calls.append(("store", ids, flags))
        return "OK", []
    def expunge(self):
        self.calls.append(("expunge",))
        return "OK", []

client = Client()
assert purge["purge"](client, datetime.date(2027, 1, 31)) == 4
assert ("search", "BEFORE", "01-Jan-2027") in client.calls, client.calls
assert [c[1] for c in client.calls if c[0] == "select"] == ['"INBOX"', '"Trash"']
assert ("store", "1,2", "\\Deleted") in client.calls

os.environ["DOCUMENTS_IMAP_USER"] = "paul@example.test"
try:
    purge["main"]()
except SystemExit as error:
    assert "REFUSED" in str(error)
else:
    raise AssertionError("purge must refuse any other mailbox")
PY
echo "PASS paperless-documents-mail"
