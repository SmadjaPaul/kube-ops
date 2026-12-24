"""Telecharge le modele de transcription une fois, et refuse tout fichier d'empreinte differente."""

import hashlib
import os
import urllib.request

URL = os.environ["MODELE_URL"]
ATTENDU = os.environ["MODELE_SHA256"]
CIBLE = "/modeles/ggml-large-v3-turbo-q5_0.bin"


def empreinte(chemin):
    with open(chemin, "rb") as flux:
        return hashlib.file_digest(flux, "sha256").hexdigest()


if not (os.path.isfile(CIBLE) and empreinte(CIBLE) == ATTENDU):
    urllib.request.urlretrieve(URL, CIBLE + ".tmp")
    if empreinte(CIBLE + ".tmp") != ATTENDU:
        os.remove(CIBLE + ".tmp")
        raise SystemExit("modele refuse : empreinte differente")
    os.replace(CIBLE + ".tmp", CIBLE)
