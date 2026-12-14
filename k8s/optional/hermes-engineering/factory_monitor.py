#!/usr/bin/env python3
"""Source de changement du job Hermes Engineering « factory-suivi » (PLT-746).

Lancé par le scheduler natif avant l'agent : aucun appel modèle. Sortie inchangée = passage
silencieux, sans jeton. Lecture seule par le client MCP de Hermes (identité mcp-engineering).
La sortie doit rester stable : ni horodatage ni ordre variable. Une source en échec sort en
erreur, ce qui n'est jamais traité comme un changement.
"""
import json
import os
import sys

sys.path.insert(0, "/opt/hermes")
os.environ.setdefault("TMPDIR", "/opt/data/hermes-home/cache")

from tools.mcp import client, discovery, loop  # noqa: E402

discovery.discover_mcp_tools()
server = next(iter(client._servers.values()))


def call(name, arguments):
    result = loop._run_on_mcp_loop(
        lambda: server.session.call_tool(name, arguments=arguments), timeout=30)
    text = "".join(getattr(part, "text", "") for part in (result.content or []))
    if getattr(result, "isError", getattr(result, "is_error", False)):
        raise SystemExit(f"{name}: {text[:200]}")
    return json.loads(text)


def label_names(issue):
    return sorted(x if isinstance(x, str) else x.get("name", "") for x in issue.get("labels") or [])


lines = []
for team in ("Platform", "Products"):
    for state in ("unstarted", "started"):
        cursor = None
        for _ in range(4):
            query = {"team": team, "state": state, "limit": 100, "fields": ["status", "labels"]}
            if cursor:
                query["cursor"] = cursor
            page = call("linear_list_issues", query)
            for issue in page["issues"]:
                lines.append(f"ticket {issue['id']} | {issue.get('status')} | {','.join(label_names(issue))}")
            cursor = page.get("cursor")
            if not page.get("hasNextPage") or not cursor:
                break

# Les deux définitions périodiques (triage, dispatch) tournent sans cesse : seul leur échec compte.
for row in call("optio_optio_list_work", {"limit": 100})["rows"]:
    state = row.get("state")
    if row.get("source") == "standalone":
        if state in ("failed", "error"):
            lines.append(f"passage en échec {row.get('workId')}")
    else:
        lines.append(f"tache {row.get('id')} | {state} | {row.get('prState') or ''} {row.get('prUrl') or ''}")

print("\n".join(sorted(set(lines))))
