#!/usr/bin/env bash
# PLT-1113 : chaque application du guide a une sonde (etiquette `app`) ou une exception motivee ; une
# application que KEDA endort est sondee par ses pods (jamais declaree en panne, jamais reveillee) ;
# l'entree des sondes est additive et a sa sortie ; chaque URL et chaque port ouvert correspondent au
# Service rendu du depot. Demande kustomize, helm et PyYAML. Cas negatifs inclus.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
source scripts/lib/render-cache.sh
rendus=()
for racine in k8s/applications/{ai/rakazo,media/immich,media/polyfin,media/bookorbit,games/romm,platform/matrix} \
  k8s/applications/catalog/{paperless,vikunja,sure,grist,miniflux,searxng,mealie,stirling-pdf} k8s/applications/platform/rustical-pilot k8s/optional/lasuite; do
  fichier="$(render_root "$racine")"
  rendus+=("$fichier")
done
python3 -I - "${rendus[@]}" <<'PY'
import copy, glob, re, sys, yaml

BB = "k8s/infrastructure/monitoring/blackbox"
CCNP = "k8s/infrastructure/network/policies/clusterwide/allow-blackbox-guide-probes.yaml"
RAKAZO = "k8s/applications/ai/rakazo/networkpolicy.yaml"
SOURCE = [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "monitoring", "app.kubernetes.io/name": "prometheus-blackbox-exporter"}}]
# Charts amont hors du depot (La Suite Docs et Drive, SparkyFitness) : (port du Service, port du pod).
HORS_DEPOT = {
    ("lasuite", "personal-docs-backend"): (80, 8000),
    ("lasuite", "personal-docs-frontend"): (80, 8080),
    ("lasuite", "personal-drive-backend"): (80, 8000),
    ("lasuite", "personal-drive-frontend"): (80, 8080),
    ("wellness", "sparkyfitness-frontend"): (80, 80),
}


# Sondes par la Gateway interne : la politique de la cible n'admet qu'elle (contrats rakazo et miniflux),
# seule la sortie blackbox vers le pod est ouverte. Nom d'hote -> (namespace, Service) attendus.
PASSERELLE = {"ai.smadja.dev": ("rakazo", "rakazo-web"), "rss.smadja.dev": ("miniflux", "miniflux")}


def routes():
    """nom d'hote -> {(namespace, service, port)} des HTTPRoute rendues sur la Gateway interne."""
    out = {}
    for path in sys.argv[1:]:
        for d in docs(path):
            if d.get("kind") != "HTTPRoute" or [r["name"] for r in d["spec"]["parentRefs"]] != ["internal"]:
                continue
            for hote in d["spec"]["hostnames"]:
                for regle in d["spec"]["rules"]:
                    for b in regle.get("backendRefs", []):
                        out.setdefault(hote, set()).add((d["metadata"].get("namespace"), b["name"], b["port"]))
    return out


def rakazo():
    """Les entrees blackbox de la politique du namespace rakazo, sous la forme d'une entree par cible."""
    out = []
    for d in docs(RAKAZO):
        for r in d["spec"].get("ingress", []):
            if r.get("fromEndpoints") == SOURCE:
                labels = {"k8s:io.kubernetes.pod.namespace": "rakazo", **d["spec"]["endpointSelector"]["matchLabels"]}
                out.append({"endpointSelector": {"matchLabels": labels}, "ingress": [r]})
    return out


def docs(path):
    return [d for d in yaml.safe_load_all(open(path)) if d]


def services():
    """(namespace, service) -> {port du Service: (port du pod, etiquettes du pod)} des racines rendues."""
    out = {}
    for path in sys.argv[1:]:
        ds = docs(path)
        pods = [(d["metadata"].get("namespace"), d["spec"]["template"]) for d in ds if d.get("kind") in ("Deployment", "StatefulSet")]
        for d in ds:
            if d.get("kind") != "Service" or not d["spec"].get("selector"):
                continue
            ns, choix = d["metadata"].get("namespace"), d["spec"]["selector"].items()
            for espace, gabarit in pods:
                labels = gabarit["metadata"]["labels"]
                if espace != ns or not choix <= labels.items():
                    continue
                noms = {p.get("name"): p["containerPort"] for c in gabarit["spec"]["containers"] for p in c.get("ports", [])}
                for p in d["spec"]["ports"]:
                    cible = p.get("targetPort", p["port"])
                    out.setdefault((ns, d["metadata"]["name"]), {})[p["port"]] = (noms.get(cible, cible), labels)
    return out


def charger():
    liste = [l.rstrip("\n").split("\t") for l in open(f"{BB}/guide-applications.tsv") if l.strip() and not l.startswith("#")]
    dormantes = []
    for path in glob.glob("k8s/**/*.yaml", recursive=True):
        if "/charts/" in path:
            continue
        text = open(path).read()
        if "kind: ScaledObject" not in text:
            continue
        for d in yaml.safe_load_all(text):
            if d and d.get("kind") == "ScaledObject" and d["spec"].get("minReplicaCount") == 0:
                dormantes.append(d["spec"]["scaleTargetRef"]["name"])
    return {
        "liste": liste,
        "values": docs(f"{BB}/values.yaml")[0],
        "pods": docs(f"{BB}/podmonitor-dormantes.yaml"),
        "egress": docs(f"{BB}/networkpolicy.yaml")[0]["spec"]["egress"],
        "entrees": [d["spec"] for d in docs(CCNP)],
        "locales": rakazo(),
        "routes": routes(),
        "dormantes": set(dormantes),
        "services": services(),
    }


def sondes(c):
    """(app, url, module, par_les_pods, guide) de chaque sonde qui porte `app`."""
    out = []
    for t in c["values"]["serviceMonitor"]["targets"]:
        app = t.get("additionalMetricsRelabels", {}).get("app")
        if app:
            out.append((app, t["url"], t["module"], False, t["name"].startswith("guide-")))
    for d in c["pods"]:
        for e in d["spec"]["podMetricsEndpoints"]:
            r = {x["targetLabel"]: x.get("replacement") for x in e["relabelings"]}
            out.append((r.get("app"), r.get("__param_target", ""), r.get("__param_module"), True, True))
    return out


def controler(c):
    err = []
    ids = [l[0] for l in c["liste"]]
    s = sondes(c)
    sondees = {x[0] for x in s}
    if len(ids) != len(set(ids)):
        err.append("identifiant en double")
    for l in c["liste"]:
        raison = l[1].strip() if len(l) > 1 else ""
        if l[0] not in sondees and not raison:
            err.append(f"sans sonde ni exception motivee: {l[0]}")
        if l[0] in sondees and raison:
            err.append(f"exception devenue inutile: {l[0]}")
    for app in sorted(sondees - set(ids)):
        err.append(f"sonde d'une application hors liste: {app}")
    ouverts = [(e["endpointSelector"]["matchLabels"], e["ingress"][0]["toPorts"][0]["ports"][0]["port"]) for e in c["entrees"] + c["locales"]]
    for app, url, module, par_pods, guide in s:
        if module not in c["values"]["config"]["modules"]:
            err.append(f"module inconnu: {module}")
        if not guide:
            continue
        g = re.match(r"https://([a-z0-9.-]+)/", url)
        if g and g.group(1) in PASSERELLE:
            ns, svc = PASSERELLE[g.group(1)]
            ports = [p for n, s_, p in c["routes"].get(g.group(1), ()) if (n, s_) == (ns, svc)]
            connu = c["services"].get((ns, svc), {}).get(ports[0]) if ports else None
            ouverte = connu and any(
                r.get("toEndpoints", [{}])[0].get("matchLabels", {}).get("k8s:io.kubernetes.pod.namespace") == ns
                and {k: v for k, v in r["toEndpoints"][0]["matchLabels"].items() if k != "k8s:io.kubernetes.pod.namespace"}.items() <= connu[1].items()
                and r["toPorts"][0]["ports"][0]["port"] == str(connu[0]) for r in c["egress"])
            if not ouverte:
                err.append(f"route ou sortie blackbox absente pour {app}: {g.group(1)}")
            continue
        m = re.match(r"http://([a-z0-9-]+)\.([a-z0-9-]+)\.svc(?:\.cluster\.local)?(?::(\d+))?/", url)
        if not m:
            err.append(f"sonde hors Service interne: {app}")
            continue
        svc, ns = m.group(1), m.group(2)
        if not par_pods and svc in c["dormantes"]:
            err.append(f"application dormante sondee hors des pods: {app}")
        port = int(m.group(3) or 80)
        if (ns, svc) in c["services"]:
            connu = c["services"][(ns, svc)].get(port)
        elif (ns, svc) in HORS_DEPOT and port == HORS_DEPOT[(ns, svc)][0]:
            connu = (HORS_DEPOT[(ns, svc)][1], None)
        else:
            connu = None
        if connu is None:
            err.append(f"Service ou port inconnu pour {app}: {svc}.{ns}:{port}")
            continue
        port_pod, labels = connu
        choisis = [{k: v for k, v in sel.items() if k != "k8s:io.kubernetes.pod.namespace"} for sel, p in ouverts
                   if sel["k8s:io.kubernetes.pod.namespace"] == ns and p == str(port_pod)]
        if labels is None:  # chart hors depot : le composant ou le nom du selecteur figure dans le nom du Service
            choisis = [x for x in choisis if all(x.get(k, "") in svc for k in ("app.kubernetes.io/name", "app.kubernetes.io/component"))]
        else:
            choisis = [x for x in choisis if x.items() <= labels.items()]
        if not choisis:
            err.append(f"aucune entree reseau pour {app}: {ns} port {port_pod}")
    for e in c["locales"]:
        sortie = {"toEndpoints": [e["endpointSelector"]], "toPorts": e["ingress"][0]["toPorts"]}
        if sortie not in c["egress"]:
            err.append(f"entree sans sortie blackbox: {e['endpointSelector']['matchLabels']}")
    for e in c["entrees"]:
        nom = e["endpointSelector"]["matchLabels"]
        if e.get("enableDefaultDeny") != {"ingress": False, "egress": False}:
            err.append(f"entree non additive: {nom}")
        if [r["fromEndpoints"] for r in e["ingress"]] != [SOURCE] or set(e) != {"endpointSelector", "enableDefaultDeny", "ingress"}:
            err.append(f"entree ouverte au-dela de blackbox: {nom}")
            continue
        sortie = {"toEndpoints": [e["endpointSelector"]], "toPorts": e["ingress"][0]["toPorts"]}
        if sortie not in c["egress"]:
            err.append(f"entree sans sortie blackbox: {nom}")
    return err


base = charger()
erreurs = controler(base)
if erreurs:
    print("\n".join(f"GUIDE_PROBES=FAIL {e}" for e in erreurs), file=sys.stderr)
    sys.exit(1)


def statiques(c):
    return c["values"]["serviceMonitor"]["targets"]


def cible(c, nom):
    return next(t for t in statiques(c) if t["name"] == nom)


def entree(c, ns):
    return next(e for e in c["entrees"] if e["endpointSelector"]["matchLabels"]["k8s:io.kubernetes.pod.namespace"] == ns)


def port_faux_des_deux_cotes(c):
    regle = entree(c, "paperless")
    sortie = next(e for e in c["egress"] if e.get("toEndpoints") == [regle["endpointSelector"]])
    for r in (regle["ingress"][0], sortie):
        r["toPorts"] = [{"ports": [{"port": "9999", "protocol": "TCP"}]}]


negatifs = {
    "sans sonde ni exception": lambda c: c["liste"].append(["nouvelle-app"]),
    "sans sonde ni exception motivee: paperless": lambda c: statiques(c).remove(cible(c, "guide-paperless")),
    "exception devenue inutile": lambda c: c["liste"].__setitem__(0, ["rakazo", "raison"]),
    "hors liste": lambda c: cible(c, "guide-sure")["additionalMetricsRelabels"].update(app="inconnue"),
    "module inconnu": lambda c: cible(c, "guide-sure").update(module="absent"),
    "hors Service interne": lambda c: cible(c, "guide-sure").update(url="https://sure.example/up"),
    "hors Service interne: sure": lambda c: cible(c, "guide-sure").update(url="http://sure.sure.svc.example.com/up"),
    "dormante sondee hors des pods": lambda c: cible(c, "guide-sure").update(url="http://mealie.mealie.svc/x"),
    "aucune entree reseau pour immich": lambda c: c["entrees"].remove(entree(c, "immich")),
    "Service ou port inconnu pour romm": lambda c: c["pods"][1]["spec"]["podMetricsEndpoints"][0]["relabelings"][3].update(replacement="http://romm.romm.svc/api/heartbeat"),
    "aucune entree reseau pour paperless": port_faux_des_deux_cotes,
    "route ou sortie blackbox absente pour miniflux": lambda c: c["routes"].pop("rss.smadja.dev"),
    "route ou sortie blackbox absente pour rakazo": lambda c: c["egress"].remove(next(e for e in c["egress"] if e.get("toEndpoints", [{}])[0].get("matchLabels", {}).get("app") == "rakazo-web")),
    "aucune entree reseau pour rakazo": lambda c: c["locales"].clear(),
    "entree non additive": lambda c: c["entrees"][0].pop("enableDefaultDeny"),
    "au-dela de blackbox": lambda c: c["entrees"][0]["ingress"][0].update(fromEndpoints=[{}]),
    "entree sans sortie": lambda c: c["egress"].clear(),
}
for attendu, casser in negatifs.items():
    mute = copy.deepcopy(base)
    casser(mute)
    if not any(attendu in e for e in controler(mute)):
        print(f"GUIDE_PROBES=FAIL cas negatif non detecte: {attendu}", file=sys.stderr)
        sys.exit(1)
print(f"GUIDE_PROBES=PASS applications={len(base['liste'])} sondes={len(sondes(base))} negatifs={len(negatifs)}")
PY
