#!/usr/bin/env python3
"""PLT-578 : collecteur DORA de la factory (kube-ops).

Le collecteur lit trois sources et produit des evenements `factory-event.v1` :

  - `linear`     : l'API GraphQL de Linear (equipe PLT) -- les tickets livres, leur
                   etat et le depot annonce dans leur description ;
  - `argocd`     : l'API d'Argo CD (compte en lecture seule) -- l'historique des
                   deploiements, donc les revisions qui ont atteint le cluster ;
  - `prometheus` : les compteurs deja scrapes (synchronisations Argo CD, sante des
                   applications, cout Optio).

Sur une fenetre glissante de sept jours, il calcule les six indicateurs demandes et
les expose au format Prometheus sur /metrics :

  factory_dora_deployment_frequency_per_day  deploiements reussis par jour
  factory_dora_lead_time_seconds             delai median ticket livre -> deploiement
  factory_dora_change_failure_rate           echecs de synchronisation / synchronisations
  factory_dora_time_to_restore_seconds       duree mediane d'une sante degradee
  factory_dora_cost_per_successful_ticket_usd cout Optio estime par ticket livre
  factory_dora_first_pass_success_rate       tickets livres en un seul deploiement

Regles :
  - lecture seule : aucune ecriture vers Linear, Argo CD ou Prometheus ;
  - aucune valeur sensible affichee ni journalisee (les jetons ne sont lus que dans
    l'en-tete de requete) ;
  - une valeur non observee est absente, jamais zero : une serie absente vaut
    "No data" dans Grafana, un zero inventerait une observation ;
  - bibliotheque standard uniquement (image alpine, aucun paquet installe).

Usage :
  python3 factory_dora.py --serve             # sert /metrics (mode cluster)
  python3 factory_dora.py --once              # ecrit l'exposition sur stdout
  python3 factory_dora.py --once --now 2026-11-29T12:00:00Z --linear-file F \
      --argocd-file F --prometheus-file F     # relecture hors reseau (tests)
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# --- contrat -----------------------------------------------------------------

EVENT_TYPE = "factory-event.v1"
SPEC_VERSION = "1.0"
WINDOW_DAYS_DEFAULT = 7
METRICS_PORT = 9465

LINEAR_URL = "https://api.linear.app/graphql"
ARGOCD_URL = "http://argocd-server.argocd.svc.cluster.local"
PROMETHEUS_URL = "http://kube-prometheus-stack-prometheus.monitoring.svc:9090"

# Au-dela de ce delai, le deploiement n'est plus rattache a la livraison.
MAX_LEAD_TIME = dt.timedelta(hours=24)
# Les phases de synchronisation Argo CD qui comptent comme un echec.
FAILED_PHASES = ("Error", "Failed")
# Le depot d'un ticket est annonce dans sa description ("Depot: kube-ops").
REPO_PATTERN = re.compile(r"(?im)^\s*d[ée]p[ôo]t\s*:\s*([A-Za-z0-9._-]+)\s*$")

EVENT_SOURCES = ("linear", "argocd")
COLLECTOR_SOURCES = ("linear", "argocd", "prometheus")


# --- helpers -----------------------------------------------------------------


def parse_ts(value):
    """ISO 8601 -> datetime UTC (None si la valeur est absente ou illisible)."""
    if not value or not isinstance(value, str):
        return None
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        stamp = dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if stamp.tzinfo is None:
        stamp = stamp.replace(tzinfo=dt.timezone.utc)
    return stamp.astimezone(dt.timezone.utc)


def iso(stamp):
    """datetime -> ISO 8601 UTC, seconde."""
    if stamp is None:
        return ""
    return stamp.astimezone(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def median(values):
    """Mediane d'une liste de nombres (None si la liste est vide)."""
    if not values:
        return None
    ordered = sorted(values)
    middle = len(ordered) // 2
    if len(ordered) % 2:
        return float(ordered[middle])
    return (float(ordered[middle - 1]) + float(ordered[middle])) / 2.0


def repository_from_url(url):
    """URL de depot git -> nom du depot (".../SmadjaPaul/kube-ops" -> "kube-ops")."""
    if not url or not isinstance(url, str):
        return ""
    trimmed = url.rstrip("/")
    if trimmed.endswith(".git"):
        trimmed = trimmed[:-4]
    return trimmed.rsplit("/", 1)[-1] if trimmed else ""


def repository_from_description(description):
    """Description d'un ticket Linear -> nom du depot annonce."""
    if not description or not isinstance(description, str):
        return ""
    match = REPO_PATTERN.search(description)
    return match.group(1) if match else ""


def make_event(source, kind, ident, when, data):
    """Un evenement `factory-event.v1` (enveloppe CloudEvents, type fige)."""
    payload = dict(data or {})
    payload["kind"] = kind
    return {
        "specversion": SPEC_VERSION,
        "type": EVENT_TYPE,
        "source": source,
        "id": str(ident),
        "time": iso(when),
        "subject": str(payload.get("repository") or payload.get("application") or ""),
        "datacontenttype": "application/json",
        "data": payload,
    }


def validate_event(event):
    """Un evenement est valide si son enveloppe et ses donnees sont conformes."""
    if not isinstance(event, dict):
        return False
    if event.get("specversion") != SPEC_VERSION or event.get("type") != EVENT_TYPE:
        return False
    if event.get("source") not in EVENT_SOURCES:
        return False
    if not isinstance(event.get("id"), str) or not event["id"]:
        return False
    if parse_ts(event.get("time")) is None:
        return False
    data = event.get("data")
    if not isinstance(data, dict) or data.get("kind") not in ("ticket", "deployment"):
        return False
    return True


# --- source linear -----------------------------------------------------------

LINEAR_QUERY = """
query($team: String!, $updated: DateTime!, $after: String) {
  issues(first: 100, after: $after,
         orderBy: {field: updatedAt, direction: DESC},
         filter: {team: {key: {eq: $team}}, updatedAt: {gte: $updated}}) {
    nodes {
      id
      identifier
      title
      description
      createdAt
      completedAt
      state { type name }
    }
    pageInfo { hasNextPage endCursor }
  }
}
"""


def linear_request(key, variables):
    """Une requete GraphQL Linear (lecture seule)."""
    request = urllib.request.Request(
        LINEAR_URL,
        data=json.dumps({"query": LINEAR_QUERY, "variables": variables}).encode(),
        headers={"Content-Type": "application/json", "Authorization": key},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        body = json.load(response)
    if body.get("errors"):
        raise RuntimeError("linear: the API returned errors")
    return body.get("data") or {}


def linear_issues(key, team, since):
    """Liste des tickets de l'equipe touches depuis `since` (pagination comprise)."""
    issues = []
    after = None
    while True:
        data = linear_request(key, {"team": team, "updated": iso(since), "after": after})
        page = data.get("issues") or {}
        issues.extend(page.get("nodes") or [])
        info = page.get("pageInfo") or {}
        if not info.get("hasNextPage"):
            break
        after = info.get("endCursor")
        if not after:
            break
    return issues


def linear_events(issues):
    """Tickets Linear -> evenements `factory-event.v1` (kind=ticket)."""
    events = []
    for issue in issues or []:
        if not isinstance(issue, dict):
            continue
        created = parse_ts(issue.get("createdAt"))
        completed = parse_ts(issue.get("completedAt"))
        state = issue.get("state") or {}
        events.append(
            make_event(
                "linear",
                "ticket",
                issue.get("identifier") or issue.get("id") or "",
                completed or created,
                {
                    "identifier": issue.get("identifier") or "",
                    "state": state.get("type") or "",
                    "state_name": state.get("name") or "",
                    "repository": repository_from_description(issue.get("description")),
                    "created_at": iso(created),
                    "completed_at": iso(completed),
                },
            )
        )
    return events


# --- source argocd -----------------------------------------------------------


def argocd_request(base_url, token, path):
    """Une lecture de l'API Argo CD (jeton dans l'en-tete, jamais journalise)."""
    request = urllib.request.Request(
        base_url.rstrip("/") + path,
        headers={"Authorization": "Bearer " + token},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def argocd_applications(payload):
    """Reponse de l'API des applications -> liste (nom, depot)."""
    applications = []
    for item in (payload or {}).get("items") or []:
        metadata = item.get("metadata") or {}
        spec = item.get("spec") or {}
        source = spec.get("source") or {}
        applications.append(
            {
                "name": metadata.get("name") or "",
                "repository": repository_from_url(source.get("repoURL")),
            }
        )
    return applications


def argocd_history(payload):
    """Reponse de l'API d'historique -> liste des deploiements.

    L'API Argo CD renvoie `{"items": [...]}` (ApplicationHistory) ; la relecture
    locale peut fournir la liste deja extraite.
    """
    if isinstance(payload, list):
        return payload
    payload = payload or {}
    return payload.get("items") or payload.get("history") or []


def argocd_events(applications, histories):
    """Historique Argo CD -> evenements `factory-event.v1` (kind=deployment)."""
    events = []
    for application in applications or []:
        name = application.get("name") or ""
        repository = application.get("repository") or ""
        for entry in histories.get(name) or []:
            deployed = parse_ts(entry.get("deployedAt"))
            started = parse_ts(entry.get("deployStartedAt"))
            source = entry.get("source") or {}
            events.append(
                make_event(
                    "argocd",
                    "deployment",
                    "%s@%s" % (name, entry.get("revision") or ""),
                    deployed,
                    {
                        "application": name,
                        "repository": repository or repository_from_url(source.get("repoURL")),
                        "revision": entry.get("revision") or "",
                        "deployed_at": iso(deployed),
                        "started_at": iso(started),
                    },
                )
            )
    return events


# --- source prometheus -------------------------------------------------------


def prometheus_queries(window_days):
    """Les requetes Prometheus de la fenetre (libelles attestes dans le depot).

    Les previews sont exclus comme dans les alertes du depot
    (k8s/infrastructure/monitoring/scrape-targets/argocd-monitoring.yaml) : une
    application de preview est ephemere, elle ne compte pas comme un deploiement
    de la factory.
    """
    window = "%ds" % int(window_days * 86400)
    return {
        "sync_total": 'sum(increase(argocd_app_sync_total{project!="previews"}[%s]))' % window,
        "failed_total": 'sum(increase(argocd_app_sync_total{phase=~"Error|Failed",project!="previews"}[%s]))' % window,
        "cost_total": "sum(increase(optio_task_cost_usd_sum[%s]))" % window,
        "degraded": 'argocd_app_info{health_status="Degraded",project!="previews"}',
    }


def prometheus_instant(base_url, query):
    """Requete instantanee a Prometheus."""
    url = base_url.rstrip("/") + "/api/v1/query?" + urllib.parse.urlencode({"query": query})
    with urllib.request.urlopen(url, timeout=30) as response:
        body = json.load(response)
    if body.get("status") != "success":
        raise RuntimeError("prometheus: the query failed")
    return body.get("data") or {}


def prometheus_range(base_url, query, start, end, step=60):
    """Requete de plage a Prometheus (historique de sante)."""
    url = base_url.rstrip("/") + "/api/v1/query_range?" + urllib.parse.urlencode(
        {"query": query, "start": start, "end": end, "step": str(step)}
    )
    with urllib.request.urlopen(url, timeout=60) as response:
        body = json.load(response)
    if body.get("status") != "success":
        raise RuntimeError("prometheus: the range query failed")
    return body.get("data") or {}


def prom_data(payload):
    """Reponse Prometheus -> sa section data.

    L'API renvoie {"status": ..., "data": {...}} ; la reponse est la meme dans les
    fixtures. La fonction accepte les deux formes.
    """
    if isinstance(payload, dict) and "data" in payload:
        return payload.get("data") or {}
    return payload or {}


def scalar(payload):
    """Valeur scalaire d'une reponse Prometheus (None si la serie est absente)."""
    for result in prom_data(payload).get("result") or []:
        try:
            return float(result["value"][1])
        except (KeyError, IndexError, TypeError, ValueError):
            continue
    return None


def degraded_periods(payload, step=60):
    """Series de sante degradee -> periodes (application, debut, fin)."""
    periods = []
    for result in prom_data(payload).get("result") or []:
        metric = result.get("metric") or {}
        application = metric.get("name") or ""
        current = None
        previous = None
        for sample in result.get("values") or []:
            try:
                stamp = dt.datetime.fromtimestamp(float(sample[0]), tz=dt.timezone.utc)
                value = float(sample[1])
            except (IndexError, TypeError, ValueError):
                continue
            if value > 0:
                if current is None:
                    current = stamp
            elif current is not None:
                # La fin de la periode est l'instant du retour a la sante.
                periods.append((application, current, stamp))
                current = None
            previous = stamp
        if current is not None:
            periods.append((application, current, previous or current))
    return periods


# --- calcul des indicateurs --------------------------------------------------


def group_by_repository(items, key):
    """Groupe les elements par depot, dans l'ordre du temps."""
    groups = {}
    for item in items:
        repository = item.get(key) or ""
        groups.setdefault(repository, []).append(item)
    return groups


def compute_indicators(events, counts, periods, cost_total, window_days, now, source_up):
    """Les six indicateurs, calcules sur la fenetre glissante.

    `events`   : les evenements `factory-event.v1` des sources Linear et Argo CD ;
    `counts`   : les compteurs de synchronisation (Prometheus) ;
    `periods`  : les periodes de sante degradee ;
    `cost_total` : None si le cout n'a pas ete observe ;
    `source_up` : etat des sources de la collecte.

    Une source hors service donne None : l'indicateur dependant de cette source est
    absent (No data dans Grafana), jamais zero.
    """
    since = now - dt.timedelta(days=window_days)

    tickets = []
    deployments = []
    for event in events:
        if not validate_event(event):
            continue
        when = parse_ts(event.get("time"))
        if when is None:
            continue
        data = event.get("data") or {}
        if data.get("kind") == "ticket":
            completed = parse_ts(data.get("completed_at"))
            if completed is None or completed < since or completed > now:
                continue
            tickets.append(data)
        elif data.get("kind") == "deployment":
            deployed = parse_ts(data.get("deployed_at"))
            if deployed is None or deployed < since or deployed > now:
                continue
            deployments.append(data)

    indicators = {}
    delivered = [t for t in tickets if t.get("state") == "completed" and t.get("completed_at")]

    # Chaque deploiement est rattache a la livraison la plus recente de son depot :
    # une seconde synchronisation du meme depot apres une livraison est une reprise.
    deployments_by_repository = group_by_repository(deployments, "repository")
    tickets_by_repository = group_by_repository(delivered, "repository")

    lead_times = []
    deployed_deliveries = 0
    first_pass = 0
    for repository, repo_tickets in tickets_by_repository.items():
        repo_deployments = sorted(
            deployments_by_repository.get(repository) or [],
            key=lambda d: d.get("deployed_at") or "",
        )
        ordered_tickets = sorted(repo_tickets, key=lambda t: t.get("completed_at") or "")
        owned_by_ticket = {ticket.get("identifier") or "": [] for ticket in ordered_tickets}
        for deployment in repo_deployments:
            deployed = parse_ts(deployment.get("deployed_at"))
            if deployed is None:
                continue
            owner = None
            for ticket in ordered_tickets:
                completed = parse_ts(ticket.get("completed_at"))
                if completed is None or deployed < completed:
                    continue
                if deployed - completed > MAX_LEAD_TIME:
                    continue
                owner = ticket
            if owner is not None:
                owned_by_ticket.setdefault(owner.get("identifier") or "", []).append(deployment)
        for ticket in ordered_tickets:
            owned = owned_by_ticket.get(ticket.get("identifier") or "") or []
            if not owned:
                continue
            completed = parse_ts(ticket.get("completed_at"))
            deployed_deliveries += 1
            lead_times.append((parse_ts(owned[0].get("deployed_at")) - completed).total_seconds())
            if len(owned) == 1:
                first_pass += 1

    # 1. Frequence de deploiement : deploiements reussis par jour.
    if not source_up.get("argocd"):
        indicators["factory_dora_deployment_frequency_per_day"] = None
    else:
        indicators["factory_dora_deployment_frequency_per_day"] = len(deployments) / float(window_days)

    # 2. Delai de livraison : du ticket livre au deploiement du meme depot.
    indicators["factory_dora_lead_time_seconds"] = median(lead_times) if source_up.get("argocd") else None

    # 3. Taux d'echec des changements : synchronisations en echec / synchronisations.
    if not source_up.get("prometheus") or not source_up.get("argocd"):
        indicators["factory_dora_change_failure_rate"] = None
    else:
        failed = counts.get("failed_total")
        if failed is None:
            # Le compteur total est observe : aucune synchronisation en echec.
            failed = 0.0 if counts.get("sync_total") is not None else None
        if failed is None:
            indicators["factory_dora_change_failure_rate"] = None
        else:
            total = failed + len(deployments)
            indicators["factory_dora_change_failure_rate"] = (failed / total) if total > 0 else None

    # 4. Temps de retablissement : duree des periodes de sante degradee.
    if not source_up.get("prometheus"):
        indicators["factory_dora_time_to_restore_seconds"] = None
    else:
        durations = [(end - start).total_seconds() for (_, start, end) in periods]
        indicators["factory_dora_time_to_restore_seconds"] = median(durations)

    # 5. Cout par ticket livre : cout Optio de la fenetre / tickets livres.
    if cost_total is None or not delivered:
        indicators["factory_dora_cost_per_successful_ticket_usd"] = None
    else:
        indicators["factory_dora_cost_per_successful_ticket_usd"] = cost_total / float(len(delivered))

    # 6. Taux de reussite au premier passage : livraisons deployees en un seul
    #    deploiement (une reprise est une seconde synchronisation du meme depot).
    if not source_up.get("argocd") or not deployed_deliveries:
        indicators["factory_dora_first_pass_success_rate"] = None
    else:
        indicators["factory_dora_first_pass_success_rate"] = first_pass / float(deployed_deliveries)

    indicators["factory_dora_successful_tickets"] = float(len(delivered))
    indicators["factory_dora_deployments"] = float(len(deployments))
    return indicators


# --- exposition Prometheus ----------------------------------------------------

METRIC_HELP = {
    "factory_dora_deployment_frequency_per_day": "Deploiements reussis par jour sur la fenetre glissante.",
    "factory_dora_lead_time_seconds": "Delai median entre la livraison du ticket et le deploiement du meme depot.",
    "factory_dora_change_failure_rate": "Part des synchronisations Argo CD en echec sur la fenetre glissante.",
    "factory_dora_time_to_restore_seconds": "Duree mediane d'une periode de sante degradee (temps de retablissement).",
    "factory_dora_cost_per_successful_ticket_usd": "Cout Optio estime par ticket livre dans la fenetre glissante.",
    "factory_dora_first_pass_success_rate": "Part des tickets livres deployes en un seul deploiement.",
    "factory_dora_successful_tickets": "Tickets livres dans la fenetre glissante.",
    "factory_dora_deployments": "Deploiements Argo CD de la fenetre glissante.",
    "factory_dora_window_days": "Largeur de la fenetre glissante, en jours.",
    "factory_dora_collector_up": "Le collecteur a-t-il produit une collecte reussie.",
    "factory_dora_last_collection_timestamp_seconds": "Horodatage de la derniere collecte reussie.",
}


def render_metrics(indicators, window_days, source_up, collected_at, up=True):
    """Les indicateurs au format texte Prometheus."""
    values = dict(indicators)
    values["factory_dora_window_days"] = float(window_days)
    values["factory_dora_collector_up"] = 1.0 if up else 0.0
    values["factory_dora_last_collection_timestamp_seconds"] = float(collected_at or 0.0)
    for source in COLLECTOR_SOURCES:
        values["factory_dora_source_up_" + source] = 1.0 if source_up.get(source) else 0.0
    lines = []
    for name in sorted(values):
        value = values[name]
        if value is None:
            continue
        lines.append("# HELP %s %s" % (name, METRIC_HELP.get(name, "Indicateur de la factory.")))
        lines.append("# TYPE %s gauge" % name)
        lines.append("%s %s" % (name, repr(float(value))))
    return "\n".join(lines) + "\n"


# --- collecte -----------------------------------------------------------------


def collect(args, now):
    """Collecte les trois sources et calcule les indicateurs.

    Renvoie (indicateurs, source_up). Une source hors service donne None pour ses
    compteurs : l'indicateur dependant de cette source est absent, jamais zero.
    Une source qui tombe ne doit pas etouffer les deux autres : chaque lecture est
    isolee, l'echec d'une source ne vaut que pour elle.
    """
    events = []
    counts = None
    periods = []
    cost_total = None
    source_up = {}

    # --- Linear
    try:
        if args.linear_file:
            with open(args.linear_file, "r", encoding="utf-8") as handle:
                payload = json.load(handle)
            issues = ((payload.get("data") or payload).get("issues") or {}).get("nodes") or []
            events.extend(linear_events(issues))
            source_up["linear"] = True
        elif args.linear_key:
            since = now - dt.timedelta(days=args.window_days)
            events.extend(linear_events(linear_issues(args.linear_key, args.linear_team, since)))
            source_up["linear"] = True
        else:
            source_up["linear"] = False
    except Exception as error:  # noqa: BLE001 - une source tombe, les autres restent
        print("factory-dora: linear unavailable: %s" % error, file=sys.stderr)
        source_up["linear"] = False

    # --- Argo CD
    try:
        if args.argocd_file:
            with open(args.argocd_file, "r", encoding="utf-8") as handle:
                payload = json.load(handle)
            applications = argocd_applications(payload.get("applications") or {})
            histories = {
                name: argocd_history(history)
                for name, history in (payload.get("history") or {}).items()
            }
            events.extend(argocd_events(applications, histories))
            source_up["argocd"] = True
        elif args.argocd_token:
            applications = argocd_applications(
                argocd_request(args.argocd_url, args.argocd_token, "/api/v1/applications")
            )
            histories = {}
            for application in applications:
                if not application.get("name"):
                    continue
                name = urllib.parse.quote(application["name"])
                try:
                    histories[application["name"]] = argocd_history(
                        argocd_request(
                            args.argocd_url,
                            args.argocd_token,
                            "/api/v1/applications/" + name + "/history",
                        )
                    )
                except urllib.error.URLError:
                    # une application illisible ne prive pas les autres de leur historique
                    histories[application["name"]] = []
            events.extend(argocd_events(applications, histories))
            source_up["argocd"] = True
        else:
            source_up["argocd"] = False
    except Exception as error:  # noqa: BLE001 - une source tombe, les autres restent
        print("factory-dora: argocd unavailable: %s" % error, file=sys.stderr)
        source_up["argocd"] = False

    # --- Prometheus
    try:
        queries = prometheus_queries(args.window_days)
        if args.prometheus_file:
            with open(args.prometheus_file, "r", encoding="utf-8") as handle:
                payload = json.load(handle)
            file_counts = {
                "sync_total": scalar(payload.get("sync_total") or {}),
                "failed_total": scalar(payload.get("failed_total") or {}),
            }
            file_periods = degraded_periods(payload.get("degraded") or {})
            file_cost = scalar(payload.get("cost_total") or {})
        elif args.prometheus_url:
            file_counts = {
                "sync_total": scalar(prometheus_instant(args.prometheus_url, queries["sync_total"])),
                "failed_total": scalar(prometheus_instant(args.prometheus_url, queries["failed_total"])),
            }
            since = now - dt.timedelta(days=args.window_days)
            file_periods = degraded_periods(
                prometheus_range(
                    args.prometheus_url,
                    queries["degraded"],
                    since.timestamp(),
                    now.timestamp(),
                )
            )
            file_cost = scalar(prometheus_instant(args.prometheus_url, queries["cost_total"]))
        else:
            file_counts = None
            file_periods = []
            file_cost = None
        counts = file_counts
        periods = file_periods
        cost_total = file_cost
        source_up["prometheus"] = counts is not None
    except Exception as error:  # noqa: BLE001 - une source tombe, les autres restent
        print("factory-dora: prometheus unavailable: %s" % error, file=sys.stderr)
        counts = None
        periods = []
        cost_total = None
        source_up["prometheus"] = False

    indicators = compute_indicators(events, counts, periods, cost_total, args.window_days, now, source_up)
    return indicators, source_up


# --- serveur -----------------------------------------------------------------


class Handler(BaseHTTPRequestHandler):
    """Sert /metrics et /healthz ; rien d'autre n'est expose."""

    state = {"exposition": ""}

    def do_GET(self):  # noqa: N802 (nom impose par BaseHTTPRequestHandler)
        path = self.path.split("?")[0]
        if path == "/healthz":
            self.respond(200, "text/plain; charset=utf-8", "ok\n")
            return
        if path != "/metrics":
            self.respond(404, "text/plain; charset=utf-8", "not found\n")
            return
        self.respond(200, "text/plain; version=0.0.4; charset=utf-8", self.state.get("exposition") or "")

    def respond(self, code, content_type, body):
        payload = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, fmt, *log_args):
        """Silence : le journal du serveur ne doit rien fuir."""


def serve(args):
    """Collecte au demarrage puis toutes les `refresh` secondes.

    Le serveur est demarre avant la premiere collecte : les sondes repondent
    meme si une source met du temps a repondre, et une collecte lente ne
    provoque pas un redemarrage du pod.
    """
    Handler.state = {"exposition": ""}
    server = ThreadingHTTPServer(("0.0.0.0", args.port), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    last = {"indicators": {}, "source_up": {}, "collected_at": 0.0}

    def refresh():
        now = dt.datetime.now(dt.timezone.utc)
        try:
            indicators, source_up = collect(args, now)
        except Exception as error:  # une source en panne ne doit pas tuer le service
            print("factory-dora: collection failed: %s" % error, file=sys.stderr)
            Handler.state["exposition"] = render_metrics(
                last["indicators"], args.window_days, last["source_up"], last["collected_at"], up=False
            )
            return
        last["indicators"] = indicators
        last["source_up"] = source_up
        last["collected_at"] = now.timestamp()
        Handler.state["exposition"] = render_metrics(indicators, args.window_days, source_up, last["collected_at"])
        missing = sorted(name for name, value in indicators.items() if value is None)
        if missing:
            print(
                "factory-dora: %d indicator(s) without a value in the window: %s"
                % (len(missing), ", ".join(missing)),
                file=sys.stderr,
            )

    refresh()
    while True:
        try:
            time.sleep(args.refresh)
            refresh()
        except KeyboardInterrupt:
            break
    server.shutdown()


def parse_args(argv):
    parser = argparse.ArgumentParser(description="Collecteur DORA de la factory (PLT-578).")
    parser.add_argument("--window-days", type=int, default=WINDOW_DAYS_DEFAULT)
    parser.add_argument("--once", action="store_true", help="ecrit l'exposition sur stdout et sort")
    parser.add_argument("--serve", action="store_true", help="sert /metrics (defaut)")
    parser.add_argument("--port", type=int, default=METRICS_PORT)
    parser.add_argument("--refresh", type=int, default=300, help="secondes entre deux collectes")
    parser.add_argument("--now", default="", help="instant de reference (tests), ISO 8601")
    parser.add_argument("--linear-key", default=os.environ.get("LINEAR_API_KEY", ""))
    parser.add_argument("--linear-team", default=os.environ.get("LINEAR_TEAM_KEY", "PLT"))
    parser.add_argument("--argocd-token", default=os.environ.get("ARGOCD_API_TOKEN", ""))
    parser.add_argument("--argocd-url", default=os.environ.get("ARGOCD_BASE_URL", ARGOCD_URL))
    parser.add_argument("--prometheus-url", default=os.environ.get("PROMETHEUS_URL", ""))
    parser.add_argument("--linear-file", default="", help="relecture locale des tickets (tests)")
    parser.add_argument("--argocd-file", default="", help="relecture locale de l'historique Argo CD (tests)")
    parser.add_argument("--prometheus-file", default="", help="relecture locale des reponses Prometheus (tests)")
    args = parser.parse_args(argv)
    if args.window_days <= 0:
        parser.error("--window-days doit etre positif")
    return args


def main(argv=None):
    args = parse_args(argv if argv is not None else sys.argv[1:])
    now = parse_ts(args.now) if args.now else dt.datetime.now(dt.timezone.utc)
    if now is None:
        print("factory-dora: --now is not a valid ISO 8601 instant", file=sys.stderr)
        return 2
    if args.once:
        indicators, source_up = collect(args, now)
        sys.stdout.write(render_metrics(indicators, args.window_days, source_up, now.timestamp()))
        return 0
    serve(args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
