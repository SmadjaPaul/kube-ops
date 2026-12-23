#!/usr/bin/env python3
"""PLT-1058 : le prochain ticket à prendre pour un agent externe. LECTURE SEULE.

Usage : LINEAR_API_KEY=… python3 scripts/optio/next-ticket.py [--limit N]

Une seule requête Linear (ISSUES_QUERY de triage.py), aucune mutation, aucun accès à Optio. L'ordre et les refus
sont ceux du dispatch : ce script lance select-actions.sh et n'a aucun tri à lui. Avant le sélecteur, il retire
les tickets commencés, réservés (label wip:…, dont wip:optio), au label Research ou dont un sous-ticket est ouvert.

Accès : une clé Linear avec la seule permission « Read ». Elle n'est jamais affichée ni passée en argument.
Sortie : une ligne JSON {"next": [...], "skipped": n}.
Codes de retour : 0 succès (liste vide comprise), 1 lecture ou sélection impossible, 2 usage ou clé absente.
Le titre d'un ticket est une donnée non sûre. Lire un ticket ne le réserve pas."""
import argparse
import json
import os
import pathlib
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.dont_write_bytecode = True
import triage  # noqa: E402

MAX_PAGES = 30


def read_issues(key, transport):
    issues, after = {}, None  # par identifiant : un ticket peut changer de page pendant la lecture
    # triage.http lie la clé à la première adresse : aucune redirection ne la transmet (test_redirect_never_gets_the_key).
    headers = {"Authorization": key, "Content-Type": "application/json"}
    for _ in range(MAX_PAGES):
        body = json.dumps({"query": triage.ISSUES_QUERY, "variables": {"after": after}}).encode()
        status, text = transport("POST", triage.LINEAR_URL, headers, body)
        try:
            payload = json.loads(text)
        except ValueError:
            payload = {}
        if status != 200 or not isinstance(payload, dict) or payload.get("errors") or not payload.get("data"):
            raise triage.TriageError(f"Linear : lecture impossible (HTTP {status})")
        page = payload["data"]["issues"]
        issues.update((node["identifier"], node) for node in page["nodes"])
        if not page["pageInfo"]["hasNextPage"]:
            return list(issues.values())
        after = page["pageInfo"]["endCursor"]
    raise triage.TriageError(f"Linear : plus de {MAX_PAGES} pages, liste incomplète")


def free(issue):
    return (issue["state"]["type"] in ("backlog", "unstarted")
            and not any(name.lower().startswith("wip:") for name in triage.label_names(issue))
            and "Research" not in triage.label_names(issue)  # écarté par le triage, pas par le sélecteur
            and not any(c["state"]["type"] in triage.OPEN_TYPES for c in triage.nodes(issue.get("children"))))


def select(issues):
    with tempfile.TemporaryDirectory(prefix="optio-next-") as folder:
        linear, work = pathlib.Path(folder, "linear.json"), pathlib.Path(folder, "work.json")
        linear.write_text(json.dumps({"data": {"issues": {"nodes": issues}}}), encoding="utf-8")
        work.write_text("[]", encoding="utf-8")
        done = subprocess.run(["bash", str(HERE / "select-actions.sh"), "--linear", str(linear), "--work", str(work),
                               "--all-eligible"], capture_output=True, text=True, timeout=120,
                              env={"PATH": os.environ.get("PATH", os.defpath)})
    if done.stderr:
        print(done.stderr.strip(), file=sys.stderr)
    if done.returncode != 0:
        raise triage.TriageError("le sélecteur a échoué")
    return json.loads(done.stdout)


def main(argv=None, env=None, transport=triage.http):
    parser = argparse.ArgumentParser(prog="optio/next-ticket.py")
    parser.add_argument("--limit", type=int, default=1)
    args = parser.parse_args(argv)
    key = (os.environ if env is None else env).get("LINEAR_API_KEY")
    if not key or args.limit < 1:
        print("optio-next-ticket: LINEAR_API_KEY absente ou --limit invalide", file=sys.stderr)
        return 2
    try:
        issues = read_issues(key, transport)
        decision = select([issue for issue in issues if free(issue)])
        chosen = [{"identifier": t["identifier"], "repo": t["repo"], "priority": t["priority"],
                   "title": triage.clean(t["title"], 200), "url": t["url"]}
                  for t in decision["create_tasks"][:args.limit]]
        print(json.dumps({"next": chosen, "skipped": len(issues) - len(decision["create_tasks"])}, ensure_ascii=False))
    except (triage.TriageError, ValueError, KeyError, TypeError, OSError, subprocess.TimeoutExpired) as error:
        # Seul un message écrit ici est affiché : une autre erreur ne donne que son type.
        detail = error if isinstance(error, triage.TriageError) else type(error).__name__
        print(f"optio-next-ticket: {triage.clean(str(detail))}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
