#!/usr/bin/env bash
# Paperless : un compte et une règle de courriel par personne, lui appartenant ; purge à 30
# jours des seules boîtes document-<prenom>@ (agent-share.yaml).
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
import datetime, json, os, runpy, sys
from unittest.mock import MagicMock

names = ("django", "django.db", "django.db.models", "django.db.models.signals", "django.contrib",
         "django.contrib.auth", "django.contrib.auth.models", "documents", "documents.models",
         "paperless_mail", "paperless_mail.models")
mods = {name: MagicMock() for name in names}
sys.modules.update(mods)

User = mods["django.contrib.auth.models"].User
Account = mods["paperless_mail.models"].MailAccount
Rule = mods["paperless_mail.models"].MailRule
logins = {"paul": 14, "maureen": 20, "corinne.smadja": 21}

def users_filter(**kwargs):
    pk = kwargs.get("pk", logins.get(kwargs.get("username")))
    found = MagicMock(pk=pk) if pk else None
    query = MagicMock()
    query.first.return_value = found
    query.exclude.return_value.first.return_value = found
    return query

User.objects.filter.side_effect = users_filter
accounts, rules = {}, {}

def account(name, defaults):
    accounts[name] = defaults
    made = MagicMock()
    made.name = name
    return made, True

def rule(account, name, defaults):
    rules[name] = dict(defaults, account=account.name)
    return MagicMock(), True

Account.objects.update_or_create.side_effect = account
Rule.objects.update_or_create.side_effect = rule
provision = runpy.run_path(os.environ["SOURCES"] + "/documents_mail.py")["provision"]

os.environ.pop("DOCUMENTS_MAILBOXES", None)
provision()
assert not accounts and not Account.objects.filter.called, "no credential must do nothing"

people = [entry.partition("=")[0] for entry in os.environ["DOCUMENTS_USERS"].split(",")]
mailboxes = {p: {"user": f"document-{p}@example.test", "password": "x-" + p} for p in people}
os.environ.update(DOCUMENTS_MAILBOXES=json.dumps(mailboxes), AGENT_SHARE_OWNER_ID="14",
                  DOCUMENTS_ADMIN_PERSON="paul")
provision()
assert sorted(rules) == ["document-corinne", "document-maureen", "document-paul"], sorted(rules)
for person, pk in {"corinne": 21, "maureen": 20, "paul": 14}.items():
    rule_ = rules["document-" + person]
    assert rule_["owner"].pk == pk
    assert "filter_to" not in rule_, "Cc and Bcc must be imported too"
    assert rule_["attachment_type"] is Rule.AttachmentProcessing.EVERYTHING, "inline files too"
    assert accounts[rule_["account"]]["username"] == f"document-{person}@example.test"
    assert accounts[rule_["account"]]["password"] == "x-" + person
Account.objects.filter.return_value.exclude.assert_called_with(name__in=list(accounts))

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
        return "OK", []
    def logout(self):
        self.calls.append(("logout",))

client = Client()
assert purge["purge"](client, datetime.date(2027, 1, 31)) == 4
assert ("search", "BEFORE", "01-Jan-2027") in client.calls, client.calls
assert [c[1] for c in client.calls if c[0] == "select"] == ['"INBOX"', '"Trash"']
assert ("store", "1,2", "\\Deleted") in client.calls

opened = []

def connect(user, password):
    opened.append(user)
    if user.startswith("document-maureen@"):
        raise OSError("down")
    return Client()

try:
    purge["main"](connect)
except SystemExit as error:
    assert error.code == 1
assert len(opened) == len(people), "one broken mailbox must not stop the others"

os.environ["DOCUMENTS_MAILBOXES"] = json.dumps({"paul": {"user": "paul@example.test", "password": "x"}})
opened.clear()
try:
    purge["main"](connect)
except SystemExit as error:
    assert "REFUSED" in str(error)
else:
    raise AssertionError("purge must refuse any other mailbox")
assert not opened
PY
echo "PASS paperless-documents-mail"
