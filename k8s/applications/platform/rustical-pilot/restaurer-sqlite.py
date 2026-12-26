"""Remplace la base de l'agenda par la copie du hook. RustiCal doit être arrêté (README).

Rien n'est supprimé : les fichiers en place sont déplacés dans avant-restauration-<date>.
"""

import datetime
import os
import shutil
import sqlite3
import sys

DONNEES = os.environ.get("RUSTICAL_DONNEES", "/var/lib/rustical")


def main():
    copie = os.path.join(DONNEES, "sauvegarde", "db.sqlite3")
    base = os.path.join(DONNEES, "db.sqlite3")
    connexion = sqlite3.connect(f"file:{copie}?mode=ro", uri=True)
    try:
        if connexion.execute("pragma integrity_check").fetchall() != [("ok",)]:
            sys.exit("restauration refusee : la copie ne passe pas integrity_check")
    finally:
        connexion.close()
    date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    avant = os.path.join(DONNEES, f"avant-restauration-{date}")
    os.mkdir(avant, 0o700)
    for suffixe in ("", "-wal", "-shm"):
        if os.path.exists(base + suffixe):
            os.rename(base + suffixe, os.path.join(avant, "db.sqlite3" + suffixe))
    shutil.copyfile(copie, base)
    print("RESTAURATION=OK anciens fichiers dans", os.path.basename(avant))


if __name__ == "__main__":
    main()
