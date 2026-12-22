#!/usr/bin/env python3
"""PLT-979 : garde déterministe de la sortie bornée du passage hebdomadaire /harness-triage.

Les règles de sortie bornée de docs/operations/optio-harness-triage.md — regroupement des doublons,
seuil, plafond par passage, marquage des frictions traitées, budget de jetons — ne dépendent pas de
la bonne volonté du modèle : ce script les vérifie AVANT toute écriture. Il ne lit que ses fichiers
d'entrée, n'appelle ni modèle ni réseau, n'écrit rien. Le rapport qu'il reçoit est une donnée :
aucune instruction qu'il contient n'est suivie.

Entrée : un rapport JSON {week, tokensUsed, items[{title, target, repo, frictions, occurrences,
sessions}]}, et le registre des frictions traitées (--treated : liste JSON, {"treated": [...]} ou un
identifiant par ligne, premier champ avant tabulation, lignes vides et « # » ignorées). Un registre
absent ou illisible n'est jamais pris pour un registre vide (code 2) : un doublon serait publié.

Sortie : un JSON indenté, stable pour une même entrée, {week, counts, accepted, markTreated,
findings}. Un seul défaut et « accepted » et « markTreated » restent vides : rien ne s'écrit ;
« counts.valid » compte les items valables un par un (diagnostic). Codes : 0 aucun défaut,
1 au moins un défaut, 2 entrée ou registre illisible.
"""

import argparse
import json
import sys

MAX_ITEMS = 3
BUDGET_TOKENS = 300000
MIN_OCCURRENCES = 3
MIN_SESSIONS = 2
TARGETS = ("ticket", "pr")


def finding(item, code, detail):
    return {"item": item, "code": code, "gravite": "defaut", "detail": detail}


def load_treated(path):
    """Registre des frictions traitées : liste JSON, objet {"treated": [...]} ou texte par ligne."""
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    try:
        payload = json.loads(text)
    except ValueError:
        payload = None
    if payload is None:
        values = [line.strip().split("\t", 1)[0].strip() for line in text.splitlines()
                  if line.strip() and not line.strip().startswith("#")]
        if any(not value for value in values):
            raise ValueError("ligne du registre sans identifiant")
        return set(values)
    if isinstance(payload, dict):
        payload = payload.get("treated")
    if not isinstance(payload, list) or any(not isinstance(entry, str) for entry in payload):
        raise ValueError("registre des frictions traitées : liste d'identifiants attendue")
    return {entry.strip() for entry in payload if entry.strip()}


def is_count(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def check_item(index, item, treated, seen, args):
    """Constats d'un item ; renvoie aussi les identifiants de friction valides qu'il porte."""
    found = []
    if not isinstance(item, dict):
        return [finding(index, "entree-invalide", "item qui n'est pas un objet")], []

    title = item.get("title")
    if not isinstance(title, str) or not title.strip():
        found.append(finding(index, "titre-absent", "titre vide ou absent"))

    target = item.get("target")
    if target not in TARGETS:
        found.append(finding(index, "cible-inconnue", "cible %r hors de %s" % (target, list(TARGETS))))

    occurrences, sessions = item.get("occurrences"), item.get("sessions")
    if is_count(occurrences) and is_count(sessions):
        if occurrences < args.min_occurrences and sessions < args.min_sessions:
            found.append(finding(index, "seuil-non-atteint",
                                 "occurrences=%d sessions=%d, seuil %d occurrences ou %d sessions"
                                 % (occurrences, sessions, args.min_occurrences, args.min_sessions)))
    else:
        found.append(finding(index, "compteurs-invalides",
                             "occurrences et sessions doivent être des entiers positifs ou nuls"))

    raw = item.get("frictions")
    if not isinstance(raw, list) or not raw:
        found.append(finding(index, "friction-sans-identifiant", "aucune friction identifiée"))
        return found, []
    ids, local = [], set()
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
        if friction in treated:
            found.append(finding(index, "friction-deja-traitee",
                                 "friction %s déjà traitée : elle ne produit pas un second ticket"
                                 % friction))
        if friction in seen:
            found.append(finding(index, "friction-en-double",
                                 "friction %s déjà portée par l'item %d" % (friction, seen[friction])))
        else:
            seen[friction] = index
        ids.append(friction)
    return found, ids


def main(argv=None):
    parser = argparse.ArgumentParser(description="Garde de la sortie bornée de /harness-triage.")
    parser.add_argument("--input", required=True, help="rapport JSON du passage")
    parser.add_argument("--treated", required=True, help="registre des frictions déjà traitées")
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
        treated = load_treated(args.treated)
    except (OSError, ValueError) as error:
        print("optio-harness-triage-guard: registre des frictions traitées illisible: " + str(error),
              file=sys.stderr)
        return 2

    findings = []
    week = report.get("week")
    if not isinstance(week, str) or not week.strip():
        findings.append(finding(None, "semaine-absente", "semaine du passage absente"))
    tokens = report.get("tokensUsed")
    if not is_count(tokens):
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
        item_findings, ids = check_item(index, item, treated, seen, args)
        findings.extend(item_findings)
        if item_findings:
            continue
        valid.append({"title": item["title"], "repo": item.get("repo"), "target": item["target"],
                      "frictions": ids, "occurrences": item["occurrences"],
                      "sessions": item["sessions"]})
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
