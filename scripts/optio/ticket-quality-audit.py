#!/usr/bin/env python3
"""PLT-722 : audit statique de la qualité de préparation des tickets candidats.

Pourquoi : le rapport d'entonnoir Linear (PLT-718) compte les tickets et les motifs
d'exclusion ; il ne dit pas pourquoi un ticket candidat est mal préparé. Ce script
relit un export de tickets et signale les défauts de préparation : ligne « Dépôt: »
absente, ambiguë ou non admise ; preuve de fin non définie ; dépendance sans état
connu, y compris archivée ; verrou incohérent ; périmètre réparti en sous-tickets.

Les constats sont des recommandations : le script ne modifie rien, ne pose aucun
label, ne clôture aucun ticket, n'appelle aucun modèle et ne lit rien hors du
fichier d'entrée. Chaque constat porte une gravité : « defaut » (contradiction
certaine) ou « information » (information manquante, la décision reste humaine).

Usage : python3 scripts/optio/ticket-quality-audit.py --input FILE [--repos a,b] [--strict]

Contrat d'entrée (réutilisable) : « --input FILE » est un JSON objet avec
  "issues"    : les tickets, en liste, ou l'enveloppe GraphQL
                {"data":{"issues":{"nodes":[...]}}}, la forme lue par select-actions.sh ;
  "selection" : facultatif, la sortie structurée de select-actions.sh
                ({"skipped":[{"id","reason","rule","motif"}]}) : ses motifs de dépôt font
                foi, l'audit n'en calcule pas d'autre ;
  "repos"     : facultatif, les dépôts admis dans Optio (liste).
Un ticket : identifier, title, description, state ({type,name} ou texte), labels
({nodes:[{name}]} ou liste), blockers[], relations.nodes[].relatedIssue,
inverseRelations.nodes[].issue (le ticket bloquant), children.nodes[].state.

Sortie : un JSON déterministe {"issues":N,"counts":{...},"findings":[{issue,code,
gravite,detail}]}. Codes de retour : 0 succès, 1 des défauts constatés avec
--strict, 2 usage ou entrée invalide.
"""
import argparse
import json
import re
import sys
from collections import Counter

# Dépôts qu'un ticket peut désigner (même liste que select-actions.sh), comparés en
# minuscules comme le dispatch (`lc == $n`).
ADMITTED_REPOS = ("kube-ops", "agent-harness", "website", "homelab-infra", "atlas", "ha-config",
                  "terraform-provider-polyfin", "terraform-provider-aiostreams")
# Échelle de preuve du dépôt : STATIC < CI < RECONCILED < RUNTIME < USER.
PROOF_LEVELS = ("STATIC", "CI", "RECONCILED", "RUNTIME", "USER")
FINISHED_STATES = ("completed", "cancelled", "canceled", "done")
# Les motifs de dépôt de la sortie structurée du dispatch : ils font foi.
DISPATCH_RULES = {"dépôt absent": "depot-absent", "dépôt ambigu": "depot-ambigu",
                   "dépôt non admis": "depot-non-admis"}
# La ligne « Dépôt: <nom> » : ligne entière, ponctuation finale ignorée ; une
# mention dans une autre phrase ne vaut pas la ligne (PLT-533).
REPO_LINE = re.compile(r"^[ \t]*d[ée]p[ôo]t[ \t]*:[ \t]*([A-Za-z0-9._-]*[A-Za-z0-9_-])"
                        r"[ \t]*[.,;:!]*[ \t]*$", re.I | re.M)
# Un critère de fin est écrit « Critère de fin : », « Preuve de fin : » ou
# « Critère d'acceptation : ». Une ligne « Reste : » ou « Niveau : » vaut aussi.
DEFINED_RE = re.compile(r"(crit[eè]re de fin|preuve de fin|crit[eè]re d'acceptation)[ \t*_>]*[:-]", re.I)
RESTE_RE = re.compile(r"^[ \t*_>|#-]*reste[ \t]*:", re.I | re.M)
# La ligne de niveau, telle que le dispatch la lit (PLT-659) : le niveau est le
# texte de la ligne, nettoyé puis mis en majuscules.
LEVEL_RE = re.compile(r"^[ \t>*-]*niveau[ \t*]*:(.*)$", re.I | re.M)


def finding(code, gravite, detail):
    return {"code": code, "gravite": gravite, "detail": detail}


def nodes_of(value):
    """Une liste de nœuds : tableau nu, ou objet {"nodes": [...]}."""
    if isinstance(value, list):
        return value
    if isinstance(value, dict) and isinstance(value.get("nodes"), list):
        return value["nodes"]
    return []


def norm_state(value):
    """L'état : "completed", {"type": ...} ou {"name": ...}."""
    if isinstance(value, dict):
        value = value.get("type") or value.get("name") or ""
    return value.lower() if isinstance(value, str) else ""


def rel_type(value):
    """Le type d'une relation : "blockedBy" et "blockedby" ne font qu'un."""
    return re.sub(r"[^a-z]", "", str(value or "").lower())


def repo_names(description):
    """Les dépôts désignés par une ligne « Dépôt: <nom> »."""
    return sorted({match.group(1).lower() for match in REPO_LINE.finditer(description or "")})


def level_claims(description):
    """Les niveaux annoncés : le texte de la ligne « niveau : », nettoyé et mis en
    majuscules comme le fait le dispatch (PLT-659)."""
    text = (description or "").replace("\u00a0", " ").replace("\u202f", " ")
    levels = set()
    for match in LEVEL_RE.finditer(text):
        level = re.sub(r"[ \t\r.*`]", "", match.group(1)).strip().upper()
        if level:
            levels.add(level)
    return levels


def blockers_of(issue):
    """Les tickets bloquants : blockers[], une relation blockedBy, ou une relation
    entrante (blocks) dont le bloqueur est dans « issue »."""
    raw = issue.get("blockers")
    found = list(raw) if isinstance(raw, list) else []
    for relation in nodes_of(issue.get("relations")):
        if rel_type(relation.get("type")) == "blockedby":
            found += [relation.get("relatedIssue")]
    for relation in nodes_of(issue.get("inverseRelations")):
        if rel_type(relation.get("type")) in ("blocks", "blockedby"):
            found += [relation.get("issue") or relation.get("relatedIssue")]
    return [{"identifier": str(blocker.get("identifier") or blocker.get("id") or ""),
             "state": norm_state(blocker.get("state")),
             "archived": bool(blocker.get("archivedAt")) or blocker.get("archived") is True}
            for blocker in found if isinstance(blocker, dict)]


def norm_issue(issue):
    """Le ticket normalisé : les seuls champs dont l'audit a besoin."""
    raw = issue.get("labels")
    items = raw if isinstance(raw, list) else nodes_of(raw)
    names = [item if isinstance(item, str) else str((item or {}).get("name") or "") for item in items]
    return {"identifier": str(issue.get("identifier") or ""),
            "description": str(issue.get("description") or ""),
            "state": norm_state(issue.get("state")),
            "labels": [name for name in names if name],
            "blockers": blockers_of(issue),
            "children": [{"identifier": str(child.get("identifier") or ""),
                          "state": norm_state(child.get("state"))}
                         for child in nodes_of(issue.get("children")) if isinstance(child, dict)]}


def issue_findings(issue, skipped, configured):
    """Les constats d'un ticket : dépôt, preuve de fin, dépendances, verrou, périmètre."""
    description = issue["description"]
    cited = repo_names(description)
    names = [name for name in cited if name in ADMITTED_REPOS]
    rule = next((entry.get("rule", "") for entry in skipped
                 if entry.get("id") == issue["identifier"]), "")
    findings = []
    # Le dépôt : la sortie structurée du dispatch fait foi quand elle est fournie.
    if rule in DISPATCH_RULES:
        findings.append(finding(DISPATCH_RULES[rule], "defaut", "motif du dispatch : " + rule))
    elif not names:
        findings.append(finding("depot-absent", "defaut", "aucune ligne « Dépôt: <dépôt> » reconnue"
                                + (" (dépôts cités : " + ", ".join(cited) + ")" if cited else "")))
    elif len(names) > 1:
        findings.append(finding("depot-ambigu", "defaut", "plusieurs dépôts désignés : " + ", ".join(names)))
    elif names[0] not in configured:
        findings.append(finding("depot-non-admis", "defaut", "dépôt non configuré dans Optio : " + names[0]))
    # La preuve de fin : elle est définie ou elle ne l'est pas ; un niveau hors de
    # l'échelle du dépôt est une contradiction certaine.
    if not (DEFINED_RE.search(description) or RESTE_RE.search(description)
            or LEVEL_RE.search(description)):
        findings.append(finding("preuve-fin-absente", "information",
                                "aucun critère de fin, preuve de fin, « Reste : » ou « Niveau : »"))
    for level in sorted(level_claims(description)):
        if level not in PROOF_LEVELS:
            findings.append(finding("preuve-fin-niveau-inconnu", "defaut", "niveau de preuve inconnu : " + level))
    # Les dépendances : un état inconnu ne conclut rien, un bloqueur non terminé
    # bloque, un bloqueur archivé et terminé ne bloque plus.
    for blocker in issue["blockers"]:
        state, identifier = blocker["state"], blocker["identifier"]
        if not state:
            findings.append(finding("dependance-etat-inconnu", "defaut",
                                    "l'état du ticket bloquant " + identifier + " est inconnu"))
        elif state in FINISHED_STATES:
            if blocker["archived"]:
                findings.append(finding("dependance-archivée", "information",
                                        identifier + " est archivée et terminée : la relation ne bloque plus"))
        elif blocker["archived"]:
            findings.append(finding("dependance-archivée", "defaut",
                                    identifier + " est archivée sans être terminée :"
                                    " la dépendance ne peut pas être satisfaite"))
        else:
            findings.append(finding("dependance-bloquante", "information",
                                    identifier + " n'est pas terminée : le ticket est bloqué"))
    # Le verrou : un seul wip:, pas de verrou sur un ticket terminé.
    locks = sorted({label.lower() for label in issue["labels"] if label.lower().startswith("wip:")})
    if len(locks) > 1:
        findings.append(finding("verrou-incoherent", "defaut", "plusieurs verrous : " + ", ".join(locks)))
    elif locks and issue["state"] in FINISHED_STATES:
        findings.append(finding("verrou-incoherent", "defaut",
                                "ticket terminé (" + issue["state"] + ") sous verrou " + locks[0]))
    # Le périmètre : un ticket dont les sous-tickets ne sont pas tous terminés
    # n'est pas une unité de travail.
    open_children = [child["identifier"] for child in issue["children"]
                     if child["state"] not in FINISHED_STATES]
    if open_children:
        findings.append(finding("perimetre-reparti", "information",
                                "sous-ticket(s) non terminé(s) : " + ", ".join(open_children)))
    return [dict(item, issue=issue["identifier"]) for item in findings]


def issues_of(payload):
    """Les tickets : la liste « issues », ou l'enveloppe GraphQL de select-actions.sh."""
    if isinstance(payload.get("issues"), dict):
        payload = {"issues": payload["issues"]}
    if isinstance(payload.get("issues"), list):
        return payload["issues"]
    data = payload.get("data")
    return nodes_of(data.get("issues")) if isinstance(data, dict) else []


def main(argv=None):
    parser = argparse.ArgumentParser(prog="optio/ticket-quality-audit.py")
    parser.add_argument("--input", required=True)
    parser.add_argument("--repos")
    parser.add_argument("--strict", action="store_true")
    args = parser.parse_args(argv)
    try:
        with open(args.input, encoding="utf-8") as handle:
            payload = json.load(handle)
    except (OSError, ValueError) as error:
        print("optio-ticket-quality-audit: invalid input file: " + str(error), file=sys.stderr)
        return 2
    raw_issues = issues_of(payload) if isinstance(payload, dict) else None
    if raw_issues is None or any(not isinstance(issue, dict) or not str(issue.get("identifier") or "")
                                 for issue in raw_issues):
        print("optio-ticket-quality-audit: invalid input: a JSON object of identified tickets is expected",
              file=sys.stderr)
        return 2
    repos = payload.get("repos") if isinstance(payload.get("repos"), list) else ADMITTED_REPOS
    configured = ([name.strip().lower() for name in (args.repos or "").split(",") if name.strip()]
                  or [str(name).lower() for name in repos])
    selection = payload.get("selection") if isinstance(payload.get("selection"), dict) else {}
    skipped = selection.get("skipped") if isinstance(selection.get("skipped"), list) else []
    findings = []
    for issue in raw_issues:
        findings += issue_findings(norm_issue(issue), skipped, configured)
    findings.sort(key=lambda item: (item["issue"], item["code"], item["detail"]))
    codes = Counter(item["code"] for item in findings)
    gravites = [item["gravite"] for item in findings]
    report = {"issues": len(raw_issues),
              "counts": {"defaut": gravites.count("defaut"), "information": gravites.count("information"),
                         "par_code": dict(sorted(codes.items()))},
              "findings": findings}
    print(json.dumps(report, ensure_ascii=False, indent=2))
    if args.strict and report["counts"]["defaut"]:
        print("optio-ticket-quality-audit: %d défaut(s) constaté(s)" % report["counts"]["defaut"],
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
