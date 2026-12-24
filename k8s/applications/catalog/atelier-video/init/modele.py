"""Telecharge le modele de transcription une fois, et refuse tout fichier d'empreinte differente."""

import hashlib
import os
import socket
import time
import urllib.request

# Empreinte et adresse (plus bas) : celles de content-factory (e2e-image-http.yml).
ATTENDU = "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"
CIBLE = "/modeles/ggml-large-v3-turbo-q5_0.bin"


def empreinte(chemin):
    with open(chemin, "rb") as flux:
        return hashlib.file_digest(flux, "sha256").hexdigest()


if not (os.path.isfile(CIBLE) and empreinte(CIBLE) == ATTENDU):
    fin = time.monotonic() + 1800  # 30 minutes pour le tout
    socket.setdefaulttimeout(60)  # 60 s sans un octet ; l'appel garde son adresse seule (semgrep)
    with urllib.request.urlopen("https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin") as source, open(CIBLE + ".tmp", "wb") as sortie:
        while bloc := source.read(1024 * 1024):
            if time.monotonic() > fin:
                raise SystemExit("modele : delai depasse")
            sortie.write(bloc)
    if empreinte(CIBLE + ".tmp") != ATTENDU:
        os.remove(CIBLE + ".tmp")
        raise SystemExit("modele refuse : empreinte differente")
    os.replace(CIBLE + ".tmp", CIBLE)
