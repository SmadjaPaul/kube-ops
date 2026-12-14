#!/usr/bin/env python3
"""PRD-205 : releve des echeances et des rappels des jetons Home Assistant / Music Assistant.

Le registre `token-deadlines.json` (source de verite) declare, par instance, l'echeance du
jeton et le delai du rappel ; les regles Prometheus du meme root arment le rappel. Statut
par instance : `REMINDER_SET` (regle armee au meme jour et au meme delai), `NO_DEADLINE`
(aucune echeance declaree), `REMINDER_MISSING` (regle absente), `REMINDER_DRIFT` (autre
date ou autre delai). Codes : 0 (releve coherent), 1 (ecart de rappel), 2 (registre
illisible). Sortie : `TOKEN_DEADLINE instance=<id> expires_at=<date|ABSENT> reminder=<date|
ABSENT> days=<n> status=<statut>` par instance, puis `TOKEN_DEADLINES=<OK|FAIL|ERROR>`.
"""

import argparse
import datetime
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STACK = os.path.join(ROOT, "k8s/infrastructure/monitoring/prometheus-stack")
ALERT_RE = re.compile(r"\s*([A-Za-z0-9_]+)")
RULE_RE = re.compile(r"vector\((\d+) - time\(\)\)\s*<=\s*(\d+) \* 86400")
EXIT = {"OK": 0, "FAIL": 1, "ERROR": 2}


def epoch(day):
    """-> epoch UTC de minuit (le meme calcul que la regle Prometheus)."""
    moment = datetime.datetime(day.year, day.month, day.day, tzinfo=datetime.timezone.utc)
    return int(moment.timestamp())


def load_registry(path):
    """-> instances valides ; leve ValueError sur un registre invalide."""
    with open(path, encoding="utf-8") as handle:
        document = json.load(handle)
    instances = document.get("instances") if isinstance(document, dict) else None
    if not isinstance(instances, list) or not instances:
        raise ValueError("instances absentes")
    for item in instances:
        if not item.get("instance") or not isinstance(item.get("reminder_days"), int):
            raise ValueError("instance invalide")
        if item.get("expires_at") is not None:
            datetime.date.fromisoformat(item["expires_at"])
    return instances


def armed_alerts(root):
    """-> {alerte: (epoch, jours)} des regles de rappel du root."""
    alerts = {}
    for item in sorted(os.scandir(root), key=lambda entry: entry.name):
        if not item.name.endswith((".yaml", ".yml")) or not item.is_file():
            continue
        with open(item.path, encoding="utf-8") as handle:
            text = handle.read()
        for chunk in text.split("- alert:")[1:]:
            match, rule = ALERT_RE.match(chunk), RULE_RE.search(chunk)
            if match and rule:
                alerts.setdefault(match.group(1), (int(rule.group(1)), int(rule.group(2))))
    return alerts


def releve(instances, alerts):
    """-> (lignes, ecarts, echeances, rappels)."""
    lines, ecarts, deadlines, reminders = [], 0, 0, 0
    for item in instances:
        name, days = item["instance"], item["reminder_days"]
        if item.get("expires_at") is None:
            lines.append(f"TOKEN_DEADLINE instance={name} expires_at=ABSENT reminder=ABSENT days={days} status=NO_DEADLINE")
            continue
        deadlines += 1
        day = datetime.date.fromisoformat(item["expires_at"])
        armed = alerts.get(item.get("alert"))
        status = "REMINDER_MISSING" if not armed else (
            "REMINDER_SET" if armed == (epoch(day), days) else "REMINDER_DRIFT")
        reminders += status == "REMINDER_SET"
        ecarts += status != "REMINDER_SET"
        reminder = day - datetime.timedelta(days=days)
        lines.append(f"TOKEN_DEADLINE instance={name} expires_at={item['expires_at']} reminder={reminder} days={days} status={status}")
    return lines, ecarts, deadlines, reminders


def releve_cli(args):
    """Releve des echeances et des rappels ; sort le verdict TOKEN_DEADLINES."""
    try:
        instances = load_registry(os.path.join(args.root, "token-deadlines.json"))
        alerts = armed_alerts(args.root)
    except (OSError, ValueError, TypeError, KeyError) as error:
        print(f"TOKEN_DEADLINES=ERROR reason={type(error).__name__}")
        return EXIT["ERROR"]
    lines, ecarts, deadlines, reminders = releve(instances, alerts)
    for line in lines:
        print(line)
    verdict = "OK" if not ecarts else "FAIL"
    print(f"TOKEN_DEADLINES={verdict} instances={len(instances)} deadlines={deadlines} reminders={reminders}")
    return EXIT[verdict]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", default=STACK, help="racine du registre et des regles")
    args = parser.parse_args(argv)
    return releve_cli(args)


if __name__ == "__main__":
    sys.exit(main())
