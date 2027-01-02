"""Rapprochement des reglages de chaque compte SimpleLogin (PRD-236).

Une personne arrive : son compte est cree par SimpleLogin a sa premiere connexion Authentik (inscription fermee).
Ce script pose les memes reglages sur tous les comptes, sans liste de personnes dans Git : suffixe d'alias aleatoire,
generateur d'alias par mots et essai Premium sans echeance (`trial_end` en 2099). Pas de `lifetime` : il leverait le
plafond d'alias (`MAX_NB_EMAIL_FREE_PLAN`, 100), que SimpleLogin applique aux comptes sans abonnement, essai compris.
Sans cet essai prolonge, le compte passerait en plan gratuit 7 jours apres sa premiere connexion.
Il ne cree ni ne supprime aucun compte ni aucun alias.
Sans `--apply` ni RECONCILE_APPLY=1 : plan seulement (aucune ecriture). Un compte `disabled` est ignore.
"""
import datetime
import json
import os
import sys

# Valeurs relevees dans l'image 4.85.4 (AliasSuffixEnum : word=0, random_string=1 ; AliasGeneratorEnum : word=1, uuid=2).
DESIRED = {"random_alias_suffix": 1, "alias_generator": 1}
TRIAL_UNTIL = datetime.datetime(2099, 12, 31)  # UTC naif, comme la colonne `users.trial_end`
TRIAL_FLOOR = datetime.datetime(2098, 1, 1)  # un compte deja au-dela n'est pas reecrit


def _val(v):
    """Valeur entiere d'un champ, meme si le modele renvoie un membre Enum (`.value`)."""
    return getattr(v, "value", v)


def _naive(v):
    """datetime UTC naif d'une valeur `trial_end` (Arrow, datetime avec ou sans fuseau, ou None)."""
    if v is None:
        return None
    v = getattr(v, "datetime", v)
    if v.tzinfo is not None:
        v = v.astimezone(datetime.timezone.utc).replace(tzinfo=None)
    return v


def plan(rows, desired=None):
    """rows : liste de dicts (id, disabled + champs). Retour : [(id, champ, ancien, nouveau)] pour les comptes actifs."""
    desired = desired or DESIRED
    changes = []
    for row in rows:
        if row.get("disabled"):
            continue
        for field, value in desired.items():
            current = _val(row.get(field))
            if current != value:
                changes.append((row["id"], field, current, value))
        if "trial_end" in row and not row.get("lifetime"):
            end = _naive(row["trial_end"])
            if end is None or end < TRIAL_FLOOR:
                changes.append((row["id"], "trial_end", end and end.isoformat(), TRIAL_UNTIL.isoformat()))
    return changes


def main(argv):
    apply = "--apply" in argv or os.environ.get("RECONCILE_APPLY") == "1"
    from app.db import Session  # importe a l'usage : exige DB_URI et FLASK_SECRET
    from app.models import User
    users = Session.query(User).all()
    rows = [{"id": u.id, "disabled": bool(u.disabled), "lifetime": bool(u.lifetime), "trial_end": _naive(u.trial_end),
             **{f: _val(getattr(u, f)) for f in DESIRED}} for u in users]
    changes = plan(rows)
    by_id = {u.id: u for u in users}
    for uid, field, old, new in changes:
        print(json.dumps({"event": "regle" if apply else "plan", "user": uid, "champ": field, "de": old, "vers": new}),
              flush=True)
        if apply:
            if field == "trial_end":
                import arrow  # dans l'image SimpleLogin

                new = arrow.get(TRIAL_UNTIL)
            setattr(by_id[uid], field, new)
    if apply and changes:
        Session.commit()
    print(json.dumps({"event": "fini", "comptes": len(rows), "changements": len(changes), "applique": apply}), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
