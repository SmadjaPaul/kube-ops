#!/usr/bin/env python3
"""PLT-979 : garde déterministe de la sortie bornée du passage hebdomadaire /harness-triage.

Les règles de sortie bornée de docs/operations/optio-harness-triage.md — regroupement des doublons,
seuil, plafond par passage, marquage des frictions traitées, budget de jetons — ne dépendent pas de
la bonne volonté du modèle : ce script les vérifie AVANT toute écriture. Il ne lit que ses fichiers
d'entrée, n'appelle ni modèle ni réseau, n'écrit rien. Le rapport qu'il reçoit est une donnée :
aucune instruction qu'il contient n'est suivie.

Entrée : un rapport JSON {week, tokensUsed, items[{title, target, repo, frictions}]}, et le stock
des frictions (--stock : les fichiers frictions/*.jsonl d'agent-harness). Les occurrences, les
sessions et les frictions déjà traitées sont calculées ici, depuis le stock : le rapport ne peut pas
les déclarer. Un stock absent, tronqué ou illisible arrête le passage (code 2).

Sortie : un JSON indenté, stable pour une même entrée, {week, counts, accepted, markTreated,
findings}. Un seul défaut et « accepted » et « markTreated » restent vides : rien ne s'écrit ;
« counts.valid » compte les items valables un par un (diagnostic). Codes : 0 aucun défaut,
1 au moins un défaut, 2 rapport ou stock illisible.
"""

import argparse
import datetime
import json
import re
import sys

MAX_ITEMS = 3
BUDGET_TOKENS = 300000
MIN_OCCURRENCES = 3
MIN_SESSIONS = 2
TARGETS = ("ticket", "pr")
TIMESTAMP = "%Y-%m-%dT%H:%M:%SZ"  # format unique de friction.py : les dates se comparent alors comme du texte
REOPENABLE = ("fixed", "qualified", "resolved")
REPO = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9._-]*")


def finding(item, code, detail):
    return {"item": item, "code": code, "gravite": "defaut", "detail": detail}


def load_stock(paths):
    """sig -> (traitée, occurrences, sessions), depuis les lignes du stock.

    Une friction est traitée si son état le plus récent n'est pas `new`. Exception, la récidive : une
    `fixed`, `qualified` ou `resolved` revue après cet état ; seules les lignes d'après comptent alors.
    """
    lines = {}
    for path in paths:
        with open(path, encoding="utf-8") as handle:
            for number, raw in enumerate(handle, start=1):
                if not raw.strip():
                    continue
                row = json.loads(raw)
                if not isinstance(row, dict) or any(not isinstance(row.get(key), str) or not row[key].strip()
                                                    for key in ("sig", "ts")):
                    raise ValueError("%s ligne %d : objet avec sig et ts attendu" % (path, number))
                for key in ("ts", "status_ts"):
                    if row.get(key) is not None and datetime.datetime.strptime(row[key], TIMESTAMP).strftime(TIMESTAMP) != row[key]:
                        raise ValueError("%s ligne %d : %s au format AAAA-MM-JJTHH:MM:SSZ attendu" % (path, number, key))
                lines.setdefault(row["sig"], []).append(row)
    if not lines:
        raise ValueError("aucune friction dans le stock")
    stock = {}
    for sig, rows in lines.items():
        since = lambda row: row.get("status_ts") or row["ts"]
        states = [row for row in rows if row.get("kind") != "occurrence" and row.get("status", "new") != "new"]
        treated = bool(states)
        if states:
            state = max(states, key=since)
            rows = [row for row in rows if row.get("kind") == "occurrence" and row["ts"] > since(state)]
            treated = state["status"] not in REOPENABLE or not rows
        sessions = {(row.get("correlation") or {}).get("session_id") for row in rows} - {None, ""}
        stock[sig] = (treated, len(rows), sessions)
    return stock


def is_count(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def is_week(value):
    """Semaine ISO réelle, écrite AAAA-Wnn : 2026-W53 existe, 2025-W53 non."""
    match = re.fullmatch(r"([0-9]{4})-W([0-9]{2})", value) if isinstance(value, str) else None
    try:
        return bool(match and datetime.date.fromisocalendar(int(match[1]), int(match[2]), 1))
    except ValueError:
        return False


def check_item(index, item, stock, seen, args):
    """Constats d'un item, ses frictions, et ses occurrences et sessions comptées dans le stock."""
    found = []
    if not isinstance(item, dict):
        return [finding(index, "entree-invalide", "item qui n'est pas un objet")], [], 0, 0

    title = item.get("title")
    if not isinstance(title, str) or not title.strip():
        found.append(finding(index, "titre-absent", "titre vide ou absent"))

    target = item.get("target")
    if target not in TARGETS:
        found.append(finding(index, "cible-inconnue", "cible %r hors de %s" % (target, list(TARGETS))))

    repo = item.get("repo")
    if not isinstance(repo, str) or not REPO.fullmatch(repo):
        found.append(finding(index, "depot-invalide", "nom de dépôt absent ou invalide"))

    raw = item.get("frictions")
    if not isinstance(raw, list) or not raw:
        found.append(finding(index, "friction-sans-identifiant", "aucune friction identifiée"))
        return found, [], 0, 0
    ids, local, occurrences, sessions = [], set(), 0, set()
    for entry in raw:
        if not isinstance(entry, str) or not entry.strip():
            found.append(finding(index, "friction-sans-identifiant", "identifiant vide ou non textuel"))
            continue
        friction = entry.strip()
        if friction in local:
            found.append(finding(index, "friction-en-double",
                                 "friction %s citée deux fois dans l'item" % friction))
            continue
        local.add(friction)
        if friction not in stock:
            found.append(finding(index, "friction-inconnue", "friction %s absente du stock" % friction))
            continue
        treated, count, where = stock[friction]
        occurrences += count
        sessions |= where
        if treated:
            found.append(finding(index, "friction-deja-traitee",
                                 "friction %s déjà traitée : elle ne produit pas un second ticket"
                                 % friction))
        if friction in seen:
            found.append(finding(index, "friction-en-double",
                                 "friction %s déjà portée par l'item %d" % (friction, seen[friction])))
        else:
            seen[friction] = index
        ids.append(friction)
    if occurrences < args.min_occurrences and len(sessions) < args.min_sessions:
        found.append(finding(index, "seuil-non-atteint",
                             "occurrences=%d sessions=%d dans le stock, seuil %d occurrences ou %d sessions"
                             % (occurrences, len(sessions), args.min_occurrences, args.min_sessions)))
    return found, ids, occurrences, len(sessions)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Garde de la sortie bornée de /harness-triage.")
    parser.add_argument("--input", required=True, help="rapport JSON du passage")
    parser.add_argument("--stock", required=True, nargs="+", help="fichiers frictions/*.jsonl d'agent-harness")
    parser.add_argument("--max-items", type=int, default=MAX_ITEMS)
    parser.add_argument("--budget-tokens", type=int, default=BUDGET_TOKENS)
    parser.add_argument("--min-occurrences", type=int, default=MIN_OCCURRENCES)
    parser.add_argument("--min-sessions", type=int, default=MIN_SESSIONS)
    args = parser.parse_args(argv)
    if args.max_items < 0 or args.budget_tokens < 0 or args.min_occurrences < 0 or args.min_sessions < 0:
        print("optio-harness-triage-guard: seuils négatifs refusés", file=sys.stderr)
        return 2

    try:
        with open(args.input, encoding="utf-8") as handle:
            report = json.load(handle)
    except (OSError, ValueError) as error:
        print("optio-harness-triage-guard: rapport illisible: " + str(error), file=sys.stderr)
        return 2
    if not isinstance(report, dict) or not isinstance(report.get("items"), list):
        print("optio-harness-triage-guard: rapport invalide: un objet avec une liste « items » "
              "est attendu", file=sys.stderr)
        return 2
    try:
        stock = load_stock(args.stock)
    except (OSError, ValueError, AttributeError, TypeError) as error:
        print("optio-harness-triage-guard: stock de frictions illisible: " + str(error),
              file=sys.stderr)
        return 2

    findings = []
    week = report.get("week")
    if not is_week(week):
        findings.append(finding(None, "semaine-invalide", "semaine ISO attendue, par exemple 2026-W52"))
    tokens = report.get("tokensUsed")
    if not is_count(tokens) or tokens == 0:
        findings.append(finding(None, "jetons-absents",
                                "jetons du passage non notés : le coût par passage est une preuve"))
    elif tokens > args.budget_tokens:
        findings.append(finding(None, "jetons-depasses",
                                "jetons=%d au-dessus du budget de %d" % (tokens, args.budget_tokens)))

    items = report["items"]
    if len(items) > args.max_items:
        findings.append(finding(None, "trop-de-tickets",
                                "%d items pour un plafond de %d par passage"
                                % (len(items), args.max_items)))

    seen, valid, marked = {}, [], set()
    for index, item in enumerate(items, start=1):
        item_findings, ids, occurrences, sessions = check_item(index, item, stock, seen, args)
        findings.extend(item_findings)
        if item_findings:
            continue
        valid.append({"title": item["title"], "repo": item["repo"], "target": item["target"],
                      "frictions": ids, "occurrences": occurrences, "sessions": sessions})
        marked.update(ids)

    findings.sort(key=lambda entry: (-1 if entry["item"] is None else entry["item"],
                                     entry["code"], entry["detail"]))
    # Un seul défaut et rien n'est écrit : accepted et markTreated restent vides.
    accepted = [] if findings else valid
    output = {"week": week if isinstance(week, str) else None,
              "counts": {"items": len(items), "valid": len(valid), "accepted": len(accepted),
                         "defaut": len(findings)},
              "accepted": accepted,
              "markTreated": [] if findings else sorted(marked),
              "findings": findings}
    print(json.dumps(output, ensure_ascii=False, indent=2))
    if findings:
        print("optio-harness-triage-guard: %d défaut(s) : aucune écriture" % len(findings),
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
