"""Ecrit /config/acces.json. Cree l'espace et la delegation de chaque personne au premier demarrage.

L'etat (identifiants, sans secret) reste sur le volume des donnees. Changer EXPIRE_LE cree une
nouvelle delegation dans le meme espace. Aucune valeur secrete n'est affichee.
"""

import hashlib
import json
import os
from pathlib import Path

from content_factory.mcp_http import amorcer

# (personne, agent) ; une ligne de plus = un jeton et une cle Postmill de plus.
PERSONNES = [("paul", "claude-cloud")]
EXPIRE_LE = os.environ["DELEGATION_EXPIRE_LE"]


def ecrire(fichier, contenu):
    """Ecriture atomique : un arret au milieu ne laisse jamais un fichier tronque."""
    provisoire = fichier.with_name(fichier.name + ".tmp")
    provisoire.write_text(contenu)
    os.replace(provisoire, fichier)


acces = []
for personne, agent in PERSONNES:
    fichier = Path(f"/donnees/acces-{personne}.json")
    etat = json.loads(fichier.read_text()) if fichier.exists() else {}
    if etat.get("expire_le") != EXPIRE_LE:
        droits = amorcer(Path("/donnees/racine"), personne, agent, EXPIRE_LE,
                         espace=etat.get("workspace_id", ""))
        etat = {**droits, "expire_le": EXPIRE_LE}
        ecrire(fichier, json.dumps(etat))
    depot = Path(f"/donnees/depot/{personne}")
    depot.mkdir(parents=True, exist_ok=True)
    jeton = Path(f"/jetons/{personne}").read_bytes().strip()
    if len(jeton) < 32:
        raise SystemExit(f"jeton de {personne} trop court")
    acces.append({"nom": f"{personne}-{agent}", "jeton_sha256": hashlib.sha256(jeton).hexdigest(),
                  "workspace_id": etat["workspace_id"], "agent": agent,
                  "delegation_id": etat["delegation_id"], "depot": str(depot),
                  "postmill_cle_fichier": f"/secrets/postmill-{personne}"})
ecrire(Path("/config/acces.json"), json.dumps({"acces": acces}))
