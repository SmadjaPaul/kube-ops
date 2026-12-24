"""Modeles de transcription et de voix (PLT-1083), empreinte exigee. `telecharger` : Job sans secret ; `verifier` : pod de l'atelier."""

import hashlib
import os
import socket
import sys
import time
import urllib.request

# Empreintes : content-factory (e2e-image-http.yml et content_factory/voix.py).
# Adresses : huggingface.co seul (networkpolicy.yaml), revision figee ; l'empreinte fait foi.
# Chaque appel garde son adresse en toutes lettres (semgrep).


def ouvrir_transcription():
    return urllib.request.urlopen("https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin")


def ouvrir_voix():
    return urllib.request.urlopen("https://huggingface.co/OllmOne/Kokoro-82M-v1.0-ONNX/resolve/c160d43de3dcea93501b2dbf89a2ed1f6db48e28/kokoro-v1.0.int8.onnx")


def ouvrir_styles():
    return urllib.request.urlopen("https://huggingface.co/fastrtc/kokoro-onnx/resolve/8d07950c9b6c87ce6809e9bba7bd494336217c2a/voices-v1.0.bin")


MODELES = {
    "ggml-large-v3-turbo-q5_0.bin": (
        "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
        ouvrir_transcription),
    "kokoro-v1.0.int8.onnx": (
        "6e742170d309016e5891a994e1ce1559c702a2ccd0075e67ef7157974f6406cb",
        ouvrir_voix),
    "voices-v1.0.bin": (
        "bca610b8308e8d99f32e6fe4197e7ec01679264efed0cac9140fe9c29f1fbf7d",
        ouvrir_styles),
}


def empreinte(chemin):
    with open(chemin, "rb") as flux:
        return hashlib.file_digest(flux, "sha256").hexdigest()


if sys.argv[1:] not in (["telecharger"], ["verifier"]):
    raise SystemExit("usage : modele.py telecharger|verifier")
fin = time.monotonic() + 1800  # 30 minutes pour le tout
socket.setdefaulttimeout(60)  # 60 s sans un octet
for nom, (attendu, ouvrir) in MODELES.items():
    cible = "/modeles/" + nom
    if os.path.isfile(cible) and empreinte(cible) == attendu:
        continue
    if sys.argv[1] == "verifier":
        raise SystemExit(f"modele {nom} absent ou d'empreinte differente : voir le Job atelier-video-modele-v2")
    with ouvrir() as source, open(cible + ".tmp", "wb") as sortie:
        while bloc := source.read(1024 * 1024):
            if time.monotonic() > fin:
                raise SystemExit("modele : delai depasse")
            sortie.write(bloc)
    if empreinte(cible + ".tmp") != attendu:
        os.remove(cible + ".tmp")
        raise SystemExit(f"modele {nom} refuse : empreinte differente")
    os.replace(cible + ".tmp", cible)
