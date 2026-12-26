"""Sauvegarde de nuit de l'espace Fichiers, et contrôle d'une copie restaurée.

OpenCloud garde les partages et les identifiants de fichiers dans les attributs étendus, sans base de
données : une copie n'est cohérente que service arrêté.

sauvegarder : 0. relance du service, avant tout le reste : un Job précédent a pu mourir pendant la coupure ;
              1. copie à chaud, service ouvert (le gros du volume, sans coupure) ;
              2. arrêt du pod, empreinte des attributs, copie finale (le reste, quelques minutes) ;
              3. relance du pod, toujours, même après un échec, un délai dépassé ou un arrêt du Job.
              Si 1 échoue, le service n'est pas arrêté et le Job échoue.
verifier    : restaure la dernière copie finale dans un volume jetable, puis compare chaque contenu
              et chaque attribut étendu au manifeste de la même copie.

Rien d'autre que des comptes n'est journalisé : ni nom de fichier, ni variable d'environnement.
"""
import hashlib
import http.client
import json
import os
import pathlib
import signal
import ssl
import subprocess
import sys
import threading
import time
import urllib.request

APP = "opencloud"
COMPTE = pathlib.Path("/var/run/secrets/kubernetes.io/serviceaccount")
API = "https://kubernetes.default.svc.cluster.local"
XATTRS = "XATTRS.jsonl"
GRACE = 30  # secondes laissées à restic pour finir ; le pod en a 120 (terminationGracePeriodSeconds)


def journal(message):
    print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), message, flush=True)


def pause(secondes):
    """Attente que SIGTERM coupe aussitôt : son gestionnaire lève SystemExit (voir `sauvegarder`).

    L'événement n'est jamais levé : pendant la relance, SIGTERM est ignoré et l'attente doit durer.
    """
    threading.Event().wait(secondes)


# --- Kubernetes -------------------------------------------------------------
def client():
    """HTTPS seulement, autorité du cluster : ni `file://`, ni redirection, ni proxy ; un refus lève HTTPError."""
    ouvreur = urllib.request.OpenerDirector()
    for gestionnaire in (
        urllib.request.HTTPSHandler(context=ssl.create_default_context(cafile=str(COMPTE / "ca.crt"))),
        urllib.request.HTTPErrorProcessor(),
        urllib.request.HTTPDefaultErrorHandler(),
        urllib.request.UnknownHandler(),
    ):
        ouvreur.add_handler(gestionnaire)
    return ouvreur


def api(methode, chemin, corps=None):
    requete = urllib.request.Request(
        API + chemin,
        method=methode,
        data=None if corps is None else json.dumps(corps).encode(),
        headers={
            "Authorization": "Bearer " + (COMPTE / "token").read_text().strip(),
            "Content-Type": "application/merge-patch+json",
        },
    )
    with client().open(requete, timeout=30) as reponse:
        return json.load(reponse)


def deployment(suffixe=""):
    return f"/apis/apps/v1/namespaces/{APP}/deployments/{APP}{suffixe}"


def attendre(condition, delai, message):
    fin = time.monotonic() + delai
    while True:
        try:
            if condition():
                return
        except (OSError, http.client.HTTPException, ValueError):
            pass  # API absente ou réponse coupée : nouvel essai jusqu'au délai.
        if time.monotonic() > fin:
            raise TimeoutError(message)
        pause(3)


def arreter():
    api("PATCH", deployment("/scale"), {"spec": {"replicas": 0}})
    pods = f"/api/v1/namespaces/{APP}/pods?labelSelector=app.kubernetes.io%2Fname%3D{APP}"

    def arrete():
        # Un pod évincé ou terminé reste listé, sans conteneur : il ne tient plus le volume.
        return all(p.get("status", {}).get("phase") in ("Failed", "Succeeded") for p in api("GET", pods)["items"])

    attendre(arrete, 180, "le pod ne s'arrête pas")
    journal("service=arrete")


def relancer():
    def demande():
        api("PATCH", deployment("/scale"), {"spec": {"replicas": 1}})
        return True

    # Large : après une panne du nœud, l'API revient plus tard que ce Job.
    attendre(demande, 1800, "relance refusée")
    journal("service=relance")


def pret():
    attendre(
        lambda: api("GET", deployment()).get("status", {}).get("readyReplicas", 0) >= 1,
        600,
        "le service n'est pas prêt",
    )
    journal("service=pret")


# --- Attributs étendus ------------------------------------------------------
def empreinte_attributs(chemin, lister=None, lire=None):
    """Empreinte des attributs `user.*` ; les valeurs ne sortent jamais d'ici."""
    lister = lister or (lambda c: os.listxattr(c, follow_symlinks=False))
    lire = lire or (lambda c, n: os.getxattr(c, n, follow_symlinks=False))
    noms = sorted(n for n in lister(chemin) if n.startswith("user."))
    somme = hashlib.sha256()
    for nom in noms:
        valeur = lire(chemin, nom)
        somme.update(f"{len(nom)}:{nom}={len(valeur)}:".encode() + valeur)
    return len(noms), somme.hexdigest()


def inventaire(racines, base="/", **acces):
    """(chemin relatif à base, nombre d'attributs, empreinte) de chaque dossier et fichier."""
    for racine in racines:
        if not os.path.isdir(racine):
            raise FileNotFoundError("source absente")
        for dossier, _, fichiers in os.walk(racine, onerror=_lever):
            for chemin in [dossier, *(os.path.join(dossier, f) for f in fichiers)]:
                nombre, somme = empreinte_attributs(chemin, **acces)
                yield os.path.relpath(chemin, base), nombre, somme


def _lever(erreur):
    raise erreur


# --- Sauvegarde -------------------------------------------------------------
def interrompre(copie):
    """Arrête tout le groupe, restic compris : SIGTERM, pour qu'il retire son verrou, puis SIGKILL."""
    for numero, delai in ((signal.SIGTERM, GRACE), (signal.SIGKILL, 10)):
        fin = time.monotonic() + delai
        try:
            os.killpg(copie.pid, numero)
            while time.monotonic() < fin:
                copie.poll()
                try:
                    os.waitpid(-copie.pid, os.WNOHANG)  # processus 1 du conteneur : il hérite de restic.
                except ChildProcessError:
                    pass
                os.killpg(copie.pid, 0)
                pause(0.2)
        except (ProcessLookupError, PermissionError):
            return  # plus personne dans le groupe


def copier(env, delai):
    copie = subprocess.Popen(["/bin/sh", "/scripts/backup-files.sh"], env=env, start_new_session=True)
    try:
        code = copie.wait(timeout=delai)
    except BaseException:
        # restic ne doit pas finir une copie finale pendant que le service repart.
        interrompre(copie)
        raise
    if code:
        raise subprocess.CalledProcessError(code, "backup-files.sh")


def a_chaud():
    """Un fichier modifié pendant la copie peut la faire échouer : trois essais."""
    for essai in range(1, 4):
        try:
            copier({**os.environ, "APP": f"{APP}-chaud"}, 8 * 3600)
            return
        except subprocess.CalledProcessError:
            journal(f"etape=chaud essai={essai} FAIL")
            pause(60)
    raise RuntimeError("copie à chaud en échec : service laissé ouvert")


def sauvegarder():
    # SIGTERM (délai du Job, éviction) devient une exception : le `finally` relance le service.
    def arret(*_):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        raise SystemExit(143)

    signal.signal(signal.SIGTERM, arret)
    relancer()
    a_chaud()
    debut = time.monotonic()
    try:
        arreter()
        manifeste = pathlib.Path(os.environ["MANIFEST_DIR"]) / XATTRS
        total = attributs = 0
        with manifeste.open("w", encoding="utf-8") as sortie:
            for ligne in inventaire(os.environ["SOURCES"].split()):
                sortie.write(json.dumps(ligne) + "\n")
                total, attributs = total + 1, attributs + ligne[1]
        journal(f"etape=attributs chemins={total} attributs={attributs}")
        if not attributs:
            raise RuntimeError("aucun attribut étendu lu : copie refusée")
        copier({**os.environ, "APP": APP, "INDEX_TAG": f"{APP}-chaud-files"}, 2700)
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        relancer()
    pret()
    journal(f"coupure_secondes={int(time.monotonic() - debut)}")
    # `forget` veut le dépôt pour lui seul. Verrous périmés seulement (pod tué net) : un verrou actif reste.
    subprocess.run(["restic", "unlock"], check=True, stdout=subprocess.DEVNULL)
    # La copie à chaud ne sert qu'à préparer la suivante.
    subprocess.run(
        ["restic", "forget", "--host", os.environ["RESTIC_HOST"], "--tag", f"{APP}-chaud-files",
         "--group-by", "host,tags", "--keep-last", "1", "--retry-lock", "30m"],
        check=True, stdout=subprocess.DEVNULL,
    )
    journal("sauvegarde=PASS")


# --- Essai de restauration --------------------------------------------------
def comparer(cible, manifeste, **acces):
    """Compare l'arbre restauré au manifeste. Rend (fichiers, chemins, écarts)."""
    cible, manifeste = pathlib.Path(cible), pathlib.Path(manifeste)
    ecarts = fichiers = 0
    with (manifeste / "SHA256SUMS").open(encoding="utf-8", errors="surrogateescape") as sommes:
        for ligne in sommes:
            attendu, chemin = ligne.rstrip("\n").split("  ", 1)
            fichiers += 1
            try:
                with (cible / chemin).open("rb") as contenu:
                    ecarts += hashlib.file_digest(contenu, "sha256").hexdigest() != attendu
            except OSError:
                ecarts += 1
    attendus = {}
    with (manifeste / XATTRS).open(encoding="utf-8") as lignes:
        for ligne in lignes:
            chemin, nombre, somme = json.loads(ligne)
            attendus[chemin] = (nombre, somme)
    for chemin, valeur in attendus.items():
        try:
            ecarts += empreinte_attributs(str(cible / chemin), **acces) != valeur
        except OSError:
            ecarts += 1
    if not fichiers or not any(nombre for nombre, _ in attendus.values()):
        raise RuntimeError("manifeste vide : essai sans valeur")
    return fichiers, len(attendus), ecarts


def verifier():
    cible = os.environ["RESTAURATION_DIR"]
    subprocess.run(
        ["restic", "restore", "latest", "--host", os.environ["RESTIC_HOST"], "--tag", f"{APP}-files",
         "--target", cible, "--retry-lock", "30m", "--quiet"],
        check=True,
    )
    fichiers, chemins, ecarts = comparer(cible, cible + os.environ["MANIFEST_DIR"])
    etat = "FAIL" if ecarts else "PASS"
    journal(f"restauration={etat} fichiers={fichiers} chemins={chemins} ecarts={ecarts}")
    return 1 if ecarts else 0


if __name__ == "__main__":
    sys.exit({"sauvegarder": sauvegarder, "verifier": verifier}[sys.argv[1]]())
