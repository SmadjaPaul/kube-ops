"""PLT-1085 : droits reels de la delegation creee au demarrage de l'atelier, sans passerelle.

Joue dans le conteneur de l'atelier par atelier.sh. Meme un agent qui se declarerait tous les droits
doit rester sans `publication.publish` : c'est la delegation enregistree qui decide.
Pose ensuite une publication factice dans cette base jetable et donne son identifiant : atelier.sh
appelle alors le vrai outil `publier` avec le vrai jeton.
Usage : droits_atelier.py [acces.json] [racine]
"""

import json
import sys
from pathlib import Path

from content_factory.atelier import PERMISSIONS_AGENT, Atelier
from content_factory.entities import new_id
from content_factory.errors import PermissionDenied
from content_factory.identity import AgentPrincipal
from content_factory.moteurs.makemyclip import MakeMyClip

fichier = sys.argv[1] if len(sys.argv) > 1 else "/config/acces.json"
racine = Path(sys.argv[2] if len(sys.argv) > 2 else "/donnees/racine")
assert "publication.publish" in PERMISSIONS_AGENT, "l'agent du test doit tout demander"
for acces in json.loads(Path(fichier).read_text())["acces"]:
    agent = AgentPrincipal(acces["agent"], scopes=PERMISSIONS_AGENT, delegation_id=acces["delegation_id"])
    atelier = Atelier(racine, MakeMyClip(), agent, workspace_id=acces["workspace_id"])
    try:
        production = atelier.lister_productions()[0]["production_id"]

        def admis(droit):
            demande = atelier._enveloppe(droit, {"production_id": production})
            try:
                atelier.bus._authorize(demande, agent)
            except PermissionDenied:
                return False
            return True

        if not admis("publication.enqueue"):  # temoin : un droit accorde passe bien ce controle
            raise SystemExit("temoin refuse : le controle ne prouve rien")
        if admis("publication.publish"):
            raise SystemExit("publication.publish admis pour un agent")
        publication = new_id("Publication")
        atelier.bus.state.put("Publication", {"id": publication, "workspace_id": acces["workspace_id"],
                                              "production_id": production, "state": "draft"})
        print(f"PUBLICATION={publication}")
    finally:
        atelier.fermer()
print("DROITS=PASS")
