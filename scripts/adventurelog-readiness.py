#!/usr/bin/env python3
"""Qualification AdventureLog du parcours Personal Experiences (PLT-826).

Porte hors ligne : ni cluster, ni secret, ni Doppler, ni ecriture dans le depot. Elle verifie
le contrat qualifie (version, licence, image epinglee, OIDC, ACL, export/restore, Immich) puis
les portes d'admission : la base PostgreSQL partagee doit declarer l'extension PostGIS (structure
CNPG `spec.postgresql.extensions[].name` ou image `cloudnative-pg/postgis`) ; tant qu'elle ne la fournit pas, AdventureLog ne doit pas
apparaitre dans l'arbre declare.

Usage : python3 -I scripts/adventurelog-readiness.py [--root RACINE] ; sortie `FACT <id> PASS|NOT_PROVEN|FAIL`,
`GATE <id> PASS|FAIL|NO_GO`, `ADVENTURELOG_ADMISSION=GO|NO_GO reason=...` ; code 1 si un point
qualifie ou une porte echoue. Preuve STATIC : aucun etat de cluster lu, aucun secret demande.
"""
import glob
import os
import re
import subprocess
import sys

# Contrat qualifie le 2026-12-08 sur AdventureLog v0.14.0 "Abisko".
# Sources : GitHub (release et tag v0.14.0), documentation amont
# (configuration/environment_variables, backups, immich_integration, social_auth/authentik).
CONTRACT = {
    "version": "v0.14.0",
    "release": "Abisko",
    "released": "2026-11-24",
    "license": "GPL-3.0",
    "image": "ghcr.io/seanmorley15/adventurelog:v0.14.0",
    "digest": "sha256:9b375cba3ba49cca2d020c0b0b6932a3153d8e3dbc08075c1c9384bfd4797807",
    "platforms": ["linux/amd64", "linux/arm64"],
    # Fournisseur allauth « OpenID Connect » ; le callback est impose par l'amont.
    "oidc": dict(provider="OpenID Connect", host="adventurelog.smadja.dev",
                 callback_path="/accounts/oidc/", redirect_regex=r"^https://adventurelog\.smadja\.dev/accounts/oidc/.*$",
                 scopes=["openid", "profile", "email"]),
    # Serveur signe-seul ; le login local reste jusqu'au premier login OIDC reussi.
    "acl": dict(DISABLE_REGISTRATION="True", ALLOW_PUBLIC_ACCESS="False",
                SOCIALACCOUNT_ALLOW_SIGNUP="False", FORCE_SOCIALACCOUNT_LOGIN="False"),
    "export_restore": ["bash scripts/backup.sh", "bash scripts/restore.sh backups/<horodatage>",
                       "Settings > Data & Storage", "manage.py import_backup"],
    # References seulement : portees de lecture, aucune copie locale des photos.
    "immich": dict(scopes=["asset.read", "asset.view", "album.read", "library.read", "user.read"],
                   copy_images_locally=False),
    "requires": "postgis",
}

KNOWN_LICENSES = ("GPL-3.0", "AGPL-3.0", "Apache-2.0", "MIT", "BSD-3-Clause")
SHARED_CLUSTER = "k8s/infrastructure/database/pg-shared-homelab/cluster.yaml"
APPS_DIR = "k8s/applications"
# Descripteurs contractuels d'une application (docs/operations/argo-app-descriptor.md) :
# `argocd-app.yaml` (homelab) ou `argocd-app.<cluster>.yaml` (l'autre cluster).
DESCRIPTOR = re.compile(r"^argocd-app(\.[a-z0-9-]+)?\.yaml$")
AGENDA_APP = "rustical-pilot"
# Client de l'autorite, pas une seconde autorite : chaque CALDAV_BASE_URL declaree doit viser RustiCal.
AGENDA_CLIENT = "mcp-gateway"
AGENDA_URL = "https://calendar.smadja.dev/caldav"
JOURNEY_APPS = ("karakeep", "miniflux", "immich")
# Sources hors perimetre (PLT-826) : API Engagement, FFRandonnee, RSS-Bridge.
FORBIDDEN_SOURCES = ("api engagement", "api-engagement", "ffrandonnee", "rss-bridge", "rss_bridge")


def read(path):
    """Contenu d'un fichier, vide s'il est illisible."""
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return handle.read()
    except (OSError, UnicodeDecodeError):
        return ""


def yq_values(expr, path):
    """Valeurs YAML lues par yq : la structure, jamais une mention textuelle."""
    try:
        proc = subprocess.run(["yq", "eval", "-r", expr, path], capture_output=True, text=True)
    except OSError:
        raise SystemExit("yq est requis pour lire les manifestes du contrat")
    return [] if proc.returncode else [l.strip() for l in proc.stdout.splitlines() if l.strip() and l.strip() != "null"]


def tree_text(directory):
    """Concatene les fichiers lisibles d'un dossier (descripteur, manifests, README)."""
    paths = [p for p in glob.glob(os.path.join(directory, "**", "*"), recursive=True) if os.path.isfile(p)]
    return "\n".join(read(p) for p in sorted(paths))


def deployed_apps(root):
    """Nom d'application -> texte de son dossier declare (descripteur contractuel)."""
    apps = {}
    for path in sorted(glob.glob(os.path.join(root, APPS_DIR, "*", "*", "argocd-app*.yaml"))):
        folder = os.path.dirname(path)
        if DESCRIPTOR.match(os.path.basename(path)):
            apps[os.path.basename(folder)] = tree_text(folder)
    return apps


def declared_postgis(root):
    """Vrai si le cluster partage declare PostGIS (extension ou image CNPG)."""
    cluster = os.path.join(root, SHARED_CLUSTER)
    return "postgis" in yq_values(".spec.postgresql.extensions[].name", cluster) or any(
        re.match(r"ghcr\.io/cloudnative-pg/postgis[:@]", image) for image in yq_values(".spec.imageName", cluster))


def facts(contract):
    """Points qualifies : (id, ok, detail)."""
    oidc, acl, immich = contract["oidc"], contract["acl"], contract["immich"]
    version, image = contract["version"], contract["image"]
    return [
        ("version_licence", version.startswith("v") and contract["license"] in KNOWN_LICENSES,
         "%s %s / %s" % (contract["release"], version, contract["license"])),
        ("image_pin", bool(re.fullmatch(r"sha256:[0-9a-f]{64}", contract["digest"])) and ":latest" not in image
         and image.endswith(":" + version), image + "@" + contract["digest"]),
        ("platforms", "linux/arm64" in contract["platforms"], ",".join(contract["platforms"])),
        ("oidc_redirect", oidc["redirect_regex"].startswith("^https://") and oidc["callback_path"] in oidc["redirect_regex"]
         and {"openid", "email"} <= set(oidc["scopes"]), oidc["redirect_regex"]),
        ("acl", acl["DISABLE_REGISTRATION"] == "True" and acl["ALLOW_PUBLIC_ACCESS"] == "False"
         and acl["SOCIALACCOUNT_ALLOW_SIGNUP"] == "False" and acl["FORCE_SOCIALACCOUNT_LOGIN"] == "False", "aclee, acces prive"),
        ("export_restore", len(contract["export_restore"]) == 4, ",".join(sorted(contract["export_restore"]))),
        ("immich_references", not immich["copy_images_locally"] and all(s.endswith((".read", ".view")) for s in immich["scopes"]),
         ",".join(immich["scopes"])),
        ("postgis_requirement", contract["requires"] == "postgis", "extension PostgreSQL requise : postgis"),
    ]


def agenda_client(name, text):
    """Vrai pour le seul client admis, si toutes ses adresses CalDAV sont celle de RustiCal."""
    urls = re.findall(r"CALDAV_BASE_URL\b[\"']?\s*,?\s*value:\s*[\"']?([^\"'\s}]+)", text)
    return name == AGENDA_CLIENT and bool(urls) and text.count("CALDAV_BASE_URL") == len(urls) and set(urls) == {AGENDA_URL}


def gates(root):
    """Portes d'admission : (id, verdict, detail)."""
    out = []
    cluster = os.path.join(root, SHARED_CLUSTER)
    image = (yq_values(".spec.imageName", cluster) or ["?"])[0]
    postgis = declared_postgis(root)
    out.append(("base_postgis", "PASS" if postgis else "NO_GO",
                ("postgis declaree dans " if postgis else "postgis absente de ") + SHARED_CLUSTER + " (" + image + ")"))
    apps = deployed_apps(root)
    leaked = sorted(n for n, t in apps.items() if "adventurelog" in t.lower())
    out.append(("deployed_tree", "PASS" if postgis or not leaked else "FAIL",
                "aucune reference AdventureLog dans l'arbre deploye" if not leaked else "references : " + ",".join(leaked)))
    agenda = sorted(n for n, t in apps.items() if "caldav" in t.lower() and not agenda_client(n, t))
    out.append(("agenda_authority", "PASS" if agenda == [AGENDA_APP] else "FAIL",
                "autorite agenda (CalDAV) : " + (",".join(agenda) if agenda else "aucune")))
    missing = [a for a in JOURNEY_APPS if a not in apps]
    out.append(("journey_authorities", "PASS" if not missing else "FAIL",
                "decouverte=karakeep,miniflux memoire=immich" if not missing else "absentes : " + ",".join(missing)))
    tree = tree_text(os.path.join(root, "k8s")).lower()
    scrapers = [token for token in FORBIDDEN_SOURCES if token in tree]
    out.append(("no_scrape_sources", "PASS" if not scrapers else "FAIL",
                "aucune source hors perimetre declaree" if not scrapers else "sources : " + ",".join(scrapers)))
    return out


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    root = argv[argv.index("--root") + 1] if "--root" in argv else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
    root = os.path.abspath(root)
    failed = False
    for name, ok, detail in facts(CONTRACT):
        proven = "NOT_PROVEN" if name in ("export_restore", "immich_references") else "PASS"  # declare, jamais execute
        print("FACT %s %s %s" % (name, proven if ok else "FAIL", detail))
        failed = failed or not ok
    results = gates(root)
    for name, verdict, detail in results:
        print("GATE %s %s %s" % (name, verdict, detail))
        failed = failed or verdict == "FAIL"
    reasons = [] if dict((n, v) for n, v, _ in results)["base_postgis"] == "PASS" else ["base_partagee_sans_postgis"]
    if "adventurelog" not in deployed_apps(root):
        reasons.append("application_non_declaree")
    print("ADVENTURELOG_ADMISSION=%s reason=%s" % ("GO" if not reasons else "NO_GO", ",".join(reasons) or "portes_ouvertes"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
