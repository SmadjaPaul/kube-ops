"""Hook Velero : écrit une copie SQLite cohérente avant la sauvegarde du volume.

Kopia lit les fichiers un par un : la base vivante (WAL) peut sortir incohérente.
La copie passe par l'API de sauvegarde en ligne de SQLite, sans arrêter l'application.
SQLITE_BASE nomme la base ; la copie va dans sauvegarde/, à côté d'elle.
"""

import os
import sqlite3
import sys
import threading

BASE = os.environ["SQLITE_BASE"]
DOSSIER = os.path.join(os.path.dirname(BASE), "sauvegarde")
CIBLE = os.path.join(DOSSIER, os.path.basename(BASE))
PARTIEL = CIBLE + ".partiel"
DELAI_S = 90


def nettoyer():
    for suffixe in ("", "-journal", "-wal", "-shm"):
        if os.path.exists(PARTIEL + suffixe):
            os.unlink(PARTIEL + suffixe)


def abandonner():
    # SQLite réessaie sans fin une base verrouillée : borne, sous le `timeout` du hook.
    try:
        os.write(2, b"copie abandonnee : base verrouillee ou disque trop lent\n")
        nettoyer()
    finally:
        os._exit(1)


def main():
    minuteur = threading.Timer(DELAI_S, abandonner)
    minuteur.daemon = True
    minuteur.start()
    os.makedirs(DOSSIER, mode=0o700, exist_ok=True)
    nettoyer()
    try:
        copier()
    finally:
        nettoyer()  # après un échec ; après un succès, le partiel est déjà renommé
    print("copie coherente ecrite", os.path.getsize(CIBLE), "octets")


def copier():
    # mode=rw : une base absente fait échouer le hook au lieu d'en créer une vide.
    origine = sqlite3.connect(f"file:{BASE}?mode=rw", uri=True)
    copie = sqlite3.connect(PARTIEL)
    try:
        origine.backup(copie)
        copie.execute("pragma journal_mode=delete")
        if copie.execute("pragma integrity_check").fetchall() != [("ok",)]:
            sys.exit("copie refusee : integrity_check en echec")
    finally:
        copie.close()
        origine.close()
    with open(PARTIEL, "rb") as f:
        os.fsync(f.fileno())
    os.replace(PARTIEL, CIBLE)


if __name__ == "__main__":
    main()
