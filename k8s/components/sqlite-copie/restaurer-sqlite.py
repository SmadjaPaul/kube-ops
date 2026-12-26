"""Remplace la base SQLITE_BASE par la copie du hook. L'application doit être arrêtée.

Rien n'est supprimé : les fichiers en place sont déplacés dans avant-restauration-<date>.
"""

import datetime
import os
import shutil
import sqlite3
import sys

def controler(copie):
    """Refuse une copie illisible, abîmée ou vide (un fichier de zéro octet passe integrity_check)."""
    connexion = sqlite3.connect(f"file:{copie}?mode=ro", uri=True)
    try:
        if connexion.execute("pragma integrity_check").fetchall() != [("ok",)]:
            sys.exit("restauration refusee : la copie ne passe pas integrity_check")
        if not connexion.execute("select count(*) from sqlite_master where type = 'table'").fetchone()[0]:
            sys.exit("restauration refusee : la copie ne contient aucune table")
    except sqlite3.DatabaseError:
        sys.exit("restauration refusee : la copie est illisible")
    finally:
        connexion.close()


def main():
    base = os.environ["SQLITE_BASE"]
    donnees, nom = os.path.split(base)
    copie = os.path.join(donnees, "sauvegarde", nom)
    controler(copie)
    nouvelle = base + ".restauration"
    try:
        # D'abord la copie complète sur le même volume : un disque plein ne touche pas la base en place.
        with open(copie, "rb") as source, open(nouvelle, "wb") as cible:
            shutil.copyfileobj(source, cible)
            cible.flush()
            os.fsync(cible.fileno())
        date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        avant = os.path.join(donnees, f"avant-restauration-{date}")
        os.mkdir(avant, 0o700)
        # -journal aussi : resté en place, il serait rejoué sur la copie restaurée.
        for suffixe in ("", "-journal", "-wal", "-shm"):
            if os.path.exists(base + suffixe):
                os.rename(base + suffixe, os.path.join(avant, nom + suffixe))
        os.replace(nouvelle, base)
    finally:
        if os.path.exists(nouvelle):
            os.unlink(nouvelle)
    print("RESTAURATION=OK anciens fichiers dans", os.path.basename(avant))


if __name__ == "__main__":
    main()
