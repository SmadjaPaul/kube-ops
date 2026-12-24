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

acces = []
for personne, agent in PERSONNES:
    fichier = Path(f"/donnees/acces-{personne}.json")
    etat = json.loads(fichier.read_text()) if fichier.exists() else {}
    if etat.get("expire_le") != EXPIRE_LE:
        droits = amorcer(Path("/donnees/racine"), personne, agent, EXPIRE_LE,
                         espace=etat.get("workspace_id", ""))
        etat = {**droits, "expire_le": EXPIRE_LE}
        fichier.write_text(json.dumps(etat))
    depot = Path(f"/donnees/depot/{personne}")
    depot.mkdir(parents=True, exist_ok=True)
    jeton = Path(f"/jetons/{personne}").read_bytes().strip()
    if len(jeton) < 32:
        raise SystemExit(f"jeton de {personne} trop court")
    acces.append({"nom": f"{personne}-{agent}", "jeton_sha256": hashlib.sha256(jeton).hexdigest(),
                  "workspace_id": etat["workspace_id"], "agent": agent,
                  "delegation_id": etat["delegation_id"], "depot": str(depot),
                  "postmill_cle_fichier": f"/secrets/postmill-{personne}"})
Path("/config/acces.json").write_text(json.dumps({"acces": acces}))
