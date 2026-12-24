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



TEAM_PREFIXES = ("PLT-", "PRD-")  # équipes Platform et Products
MAX_PAGES = 20


def unexpected(reason):
    raise SystemExit(f"linear_ListIssues: réponse inattendue ({reason})")


def linear_tickets(call):
    """Tickets ouverts (identifiant, état, labels) de Platform et Products, toutes pages.

    Une forme inattendue ou un relevé incomplet sort en erreur : jamais « aucun ticket » par défaut.
    """
    tickets = []
    skip = 0
    for _ in range(MAX_PAGES):
        answer = call("linear_ListIssues", {
            "view": {"type": "All"},
            "filter": {"statusType": {"$is": ["unstarted", "started"]}},
            "select": {"identifier": True, "status": True, "labels": True},
            "orderBy": "createdAt", "limit": 50, "skip": skip})
        try:
            issues, has_more = answer["issues"], answer["page"]["hasMore"]
            if not isinstance(issues, list) or not isinstance(has_more, bool):
                unexpected("issues ou hasMore")
            for issue in issues:
                identifier, status = issue["identifier"], issue["status"]
                if not isinstance(identifier, str) or not isinstance(status, str):
                    unexpected("identifier ou status")
                # Un label groupé arrive « Groupe › nom » : seul le nom compte.
                names = sorted(label["name"].rsplit(" › ", 1)[-1] for label in issue["labels"])
                tickets.append((identifier, status, names))
        except (KeyError, TypeError, AttributeError) as error:
            unexpected(f"{type(error).__name__} {error}")
        if not has_more:
            kept = [t for t in tickets if t[0].startswith(TEAM_PREFIXES)]
            if tickets and not kept:
                unexpected("aucun identifiant Platform ou Products")
            return kept
        if not issues:
            unexpected("page vide avec hasMore")
        skip += len(issues)
    unexpected(f"plus de {MAX_PAGES} pages")


def active_queue(tickets):
    """Tickets actifs de la file : wip:optio sans Needs-operator (en attente de Paul, hors plafond).

    `tickets` : (état, noms de labels) des tickets ouverts. Un ticket Done ou Canceled n'est jamais relevé
    (le relevé ne lit que unstarted et started) ; on l'exclut aussi ici par prudence.
    """
    return sum(1 for status, labels in tickets
               if status not in ("Done", "Canceled", "Cancelled", "Duplicate")
               and "wip:optio" in labels
               and "needs-operator" not in {label.lower() for label in labels})


def main():
    sys.path.insert(0, "/opt/hermes")
    os.environ.setdefault("TMPDIR", "/opt/data/hermes-home/cache")
    from tools.mcp import client, discovery, loop

    discovery.discover_mcp_tools()
    server = next(iter(client._servers.values()))

    def call(name, arguments):
        result = loop._run_on_mcp_loop(
            lambda: server.session.call_tool(name, arguments=arguments), timeout=30)
        text = "".join(getattr(part, "text", "") for part in (result.content or []))
        if getattr(result, "isError", getattr(result, "is_error", False)):
            raise SystemExit(f"{name}: {text[:200]}")
        return json.loads(text)

    lines = []
    tickets = []
    for identifier, status, names in linear_tickets(call):
        tickets.append((status, names))
        lines.append(f"ticket {identifier} | {status} | {','.join(names)}")

    # Plafond de la file : tickets actifs seulement (PLT-746), pas tous les ouverts.
    lines.append(f"file-active wip:optio={active_queue(tickets)}")

    # Les deux définitions périodiques (triage, dispatch) tournent sans cesse : seul leur échec compte.
    for row in call("optio_optio_list_work", {"limit": 100})["rows"]:
        state = row.get("state")
        if row.get("source") == "standalone":
            if state in ("failed", "error"):
                lines.append(f"passage en échec {row.get('workId')}")
        else:
            lines.append(f"tache {row.get('id')} | {state} | {row.get('prState') or ''} {row.get('prUrl') or ''}")

    print("\n".join(sorted(set(lines))))


if __name__ == "__main__":
    main()
