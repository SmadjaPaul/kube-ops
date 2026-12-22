"""Simulateur minimal de metricRelabelings Prometheus pour les tests statiques.

Regex ancrées, séparateur `;` et regex `(.*)` par défaut. Une action ou un remplacement non simulé
lève ValueError : le test échoue au lieu de conclure sans preuve.
"""
import re


def relabel(rules, labels):
    """Étiquettes de la série après la chaîne, ou None si elle est supprimée."""
    labels = dict(labels)
    for rule in rules:
        action = rule.get("action", "replace")
        regex = rule.get("regex", "(.*)")
        if action == "labeldrop":
            labels = {k: v for k, v in labels.items() if not re.fullmatch(regex, k)}
            continue
        value = rule.get("separator", ";").join(labels.get(name, "") for name in rule.get("sourceLabels", []))
        matched = re.fullmatch(regex, value) is not None
        if action in ("drop", "keep"):
            if matched == (action == "drop"):
                return None
        elif action == "replace" and "$" not in rule.get("replacement", "$1"):
            if matched:
                labels[rule["targetLabel"]] = rule["replacement"]
        else:
            raise ValueError(f"relabeling non simulé : {rule}")
    return labels
