#!/usr/bin/env python3
"""PRD-205 : releve des echeances et des rappels des jetons HA / MA.

Registre `token-deadlines.json` (source de verite) et regles Prometheus deployees par la
kustomization du meme root ; statuts, codes de sortie et format des lignes :
cf. docs/runbooks/music-assistant-reconcile.md.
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
RULE_RE = re.compile(r"expr: \|-\n +vector\((\d+) - time\(\)\) <= (\d+) \* 86400 *\n +labels:")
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
        if not isinstance(item, dict) or not item.get("instance") or not isinstance(item.get("reminder_days"), int):
            raise ValueError("instance invalide")
        if item.get("expires_at") is not None:
            datetime.date.fromisoformat(item["expires_at"])
    return instances


def armed_alerts(root, expected):
    """-> (regles armees, regles invalides) : seules les ressources declarees par la
    kustomization sont deployees par Argo, et une regle attendue mais non conforme est
    signalee au lieu d'etre ignoree en silence."""
    armed, invalid = {}, set()
    with open(os.path.join(root, "kustomization.yaml"), encoding="utf-8") as handle:
        kustomization = handle.read()
    for item in sorted(os.scandir(root), key=lambda entry: entry.name):
        if not item.name.endswith((".yaml", ".yml")) or not item.is_file():
            continue
        if not re.search(rf"^\s*-\s+{re.escape(item.name)}\s*$", kustomization, re.MULTILINE):
            continue
        with open(item.path, encoding="utf-8") as handle:
            text = handle.read()
        for chunk in text.split("- alert:")[1:]:
            match, rule = ALERT_RE.match(chunk), RULE_RE.search(chunk)
            if not match:
                continue
            name = match.group(1)
            if rule:
                armed.setdefault(name, (int(rule.group(1)), int(rule.group(2))))
            elif name in expected:
                invalid.add(name)
    return armed, invalid


def releve(instances, alerts, invalid):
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
        if item.get("alert") in invalid:
            status = "REMINDER_INVALID"
        elif not armed:
            status = "REMINDER_MISSING"
        else:
            status = "REMINDER_SET" if armed == (epoch(day), days) else "REMINDER_DRIFT"
        reminders += status == "REMINDER_SET"
        ecarts += status != "REMINDER_SET"
        reminder = day - datetime.timedelta(days=days)
        lines.append(f"TOKEN_DEADLINE instance={name} expires_at={item['expires_at']} reminder={reminder} days={days} status={status}")
    return lines, ecarts, deadlines, reminders


def releve_cli(args):
    """Releve des echeances et des rappels ; sort le verdict TOKEN_DEADLINES."""
    try:
        instances = load_registry(os.path.join(args.root, "token-deadlines.json"))
        expected = {item.get("alert") for item in instances if item.get("alert")}
        alerts, invalid = armed_alerts(args.root, expected)
    except (AttributeError, OSError, ValueError, TypeError, KeyError) as error:
        print(f"TOKEN_DEADLINES=ERROR reason={type(error).__name__}")
        return EXIT["ERROR"]
    lines, ecarts, deadlines, reminders = releve(instances, alerts, invalid)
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
