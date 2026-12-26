"""Hook Velero : écrit une copie SQLite cohérente de l'agenda avant la sauvegarde du volume.

Kopia lit les fichiers un par un : la base vivante (WAL) peut sortir incohérente.
La copie passe par l'API de sauvegarde en ligne de SQLite, sans arrêter RustiCal.
"""

import os
import sqlite3
import sys
import threading

DONNEES = "/var/lib/rustical"
BASE = os.path.join(DONNEES, "db.sqlite3")
DOSSIER = os.path.join(DONNEES, "sauvegarde")
DELAI_S = 90


def abandonner():
    # SQLite réessaie sans fin une base verrouillée : borne, sous le `timeout` du hook.
    os.write(2, b"copie abandonnee : base verrouillee ou disque trop lent\n")
    os._exit(1)


def main():
    minuteur = threading.Timer(DELAI_S, abandonner)
    minuteur.daemon = True
    minuteur.start()
    os.makedirs(DOSSIER, mode=0o700, exist_ok=True)
    cible = os.path.join(DOSSIER, "db.sqlite3")
    partiel = cible + ".partiel"
    if os.path.exists(partiel):
        os.unlink(partiel)
    # mode=rw : une base absente fait échouer le hook au lieu d'en créer une vide.
    origine = sqlite3.connect(f"file:{BASE}?mode=rw", uri=True)
    copie = sqlite3.connect(partiel)
    try:
        origine.backup(copie)
        copie.execute("pragma journal_mode=delete")
        if copie.execute("pragma integrity_check").fetchall() != [("ok",)]:
            sys.exit("copie refusee : integrity_check en echec")
    finally:
        copie.close()
        origine.close()
    with open(partiel, "rb") as f:
        os.fsync(f.fileno())
    os.replace(partiel, cible)
    print("copie coherente ecrite", os.path.getsize(cible), "octets")


if __name__ == "__main__":
    main()
