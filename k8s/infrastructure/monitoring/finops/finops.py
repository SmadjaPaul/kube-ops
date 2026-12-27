"""PLT-1133 : relevé quotidien des coûts, en lecture seule, bibliothèque standard seulement.

Le relevé va dans le journal du pod : une ligne `finops_<mesure>{étiquettes} valeur`.
Alloy porte le journal à Loki et le tableau Grafana « Coûts » le lit.

Une seule alerte : le total du mois des plateformes (hors abonnements de modèles) au-dessus du
seuil est envoyé à l'Alertmanager du cluster, qui le porte à ntfy.

Règle : inconnu n'est jamais zéro. Une source sans jeton, en erreur ou sans ligne
exploitable rend `finops_source_status{status="inconnu"}` et aucun montant. Le travail réussit.
Aucune valeur de secret n'est écrite dans le journal : la raison d'un échec est un code HTTP
ou un type d'erreur.
"""

import base64
import datetime as dt
import functools
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from email.utils import format_datetime
from pathlib import Path

CLOUDFLARE_API = "https://api.cloudflare.com/client/v4"
GITHUB_API = "https://api.github.com"
GOOGLE_STS_URL = "https://sts.googleapis.com/v1/token"
GOOGLE_IAM_API = "https://iamcredentials.googleapis.com/v1"
BIGQUERY_API = "https://bigquery.googleapis.com/bigquery/v2"
KEY_PREFIX = "FINOPS_"
ALERTMANAGER_URL = "http://kube-prometheus-stack-alertmanager.monitoring.svc:9093/api/v2/alerts"
RUNBOOK_URL = ("https://github.com/SmadjaPaul/kube-ops/blob/main/docs/operations/"
               "alert-runbooks.md#finopsplatformcosthigh")

METRICS = (
    "finops_source_status",
    "finops_cost",
    "finops_usage",
    "finops_r2_operations",
    "finops_r2_storage_gb_month",
    "finops_total_eur",
    "finops_unknown_sources",
    "finops_budget_eur",
    "finops_amount_age_days",
    "finops_platform_month_eur",
    "finops_platform_budget_eur",
    "finops_platforms_total_eur",
)

# Classes de facturation R2 (developers.cloudflare.com/r2/pricing). Une opération absente
# de ces listes va dans « autre » : elle reste visible au lieu d'être comptée à zéro.
R2_CLASS_A = frozenset((
    "ListBuckets PutBucket ListObjects PutObject CopyObject CreateMultipartUpload UploadPart "
    "UploadPartCopy CompleteMultipartUpload ListMultipartUploads ListParts "
    "LifecycleStorageTierTransition PutBucketEncryption PutBucketCors PutBucketLifecycleConfiguration"
).split())
R2_CLASS_B = frozenset((
    "HeadBucket HeadObject GetObject UsageSummary GetBucketEncryption GetBucketLocation "
    "GetBucketCors GetBucketLifecycleConfiguration"
).split())
R2_FREE = frozenset("DeleteObject DeleteBucket AbortMultipartUpload".split())


class Unknown(Exception):
    """La source ne donne pas de chiffre ; le message est la raison écrite au journal."""


def http(method, url, headers, body=None):
    if not url.startswith("https://") and url != ALERTMANAGER_URL:  # urllib sait aussi lire file://
        raise Unknown("adresse refusée")
    request = urllib.request.Request(url, data=body, method=method)
    for name, value in headers.items():
        # Non retransmis en cas de redirection : le jeton ne suit pas vers un autre hôte.
        request.add_unredirected_header(name, value)
    try:
        # Adresse vérifiée ci-dessus ; les hôtes sont des constantes du module.
        with urllib.request.urlopen(request, timeout=60) as response:  # nosemgrep: dynamic-urllib-use-detected
            return response.status, dict(response.headers), response.read()
    except urllib.error.HTTPError as error:
        return error.code, dict(error.headers or {}), b""


def call(fetch, method, url, headers, body=None):
    status, response_headers, raw = fetch(method, url, headers, body)
    if status != 200:
        raise Unknown(f"HTTP {status}")
    return response_headers, json.loads(raw)


def months(today, count=3):
    """Mois courant et précédents : (AAAA-MM, premier jour, lendemain du dernier jour relu)."""
    result, first = [], today.replace(day=1)
    for _ in range(count):
        after = (first + dt.timedelta(days=32)).replace(day=1)
        result.append((first.strftime("%Y-%m"), first, min(after, today + dt.timedelta(days=1))))
        first = (first - dt.timedelta(days=1)).replace(day=1)
    return result


def clean(value):
    return re.sub(r'[\x00-\x1f"\\{}]+', " ", str(value)).strip() or "?"


def line(metric, value, **labels):
    text = ",".join(f'{name}="{clean(label)}"' for name, label in labels.items())
    number = f"{float(value):.6f}".rstrip("0").rstrip(".")  # jamais de notation « e »
    return f"{metric}{{{text}}} {number}"


def secret(secrets, name):
    value = secrets.get(KEY_PREFIX + name, "").strip()
    if not value:
        raise Unknown("jeton absent")
    return value


# --- RS256 (signature Oracle), sans dépendance - ------------------------------

def _der(data, offset):
    tag, length, offset = data[offset], data[offset + 1], offset + 2
    if length & 0x80:
        size = length & 0x7F
        length, offset = int.from_bytes(data[offset:offset + size], "big"), offset + size
    return tag, data[offset:offset + length], offset + length


def _der_items(data):
    offset = 0
    while offset < len(data):
        tag, value, offset = _der(data, offset)
        yield tag, value


def rsa_private_key(pem):
    """(n, d) d'une clé PEM PKCS#8 ou PKCS#1 non chiffrée."""
    found = re.search(r"-----BEGIN (RSA )?PRIVATE KEY-----(.*?)-----END (RSA )?PRIVATE KEY-----", pem, re.S)
    if not found:
        raise Unknown("clé privée illisible")
    try:
        items = list(_der_items(_der(base64.b64decode("".join(found.group(2).split())), 0)[1]))
        if items[1][0] == 0x30:  # PKCS#8 : la clé PKCS#1 est dans l'OCTET STRING
            items = list(_der_items(_der(items[2][1], 0)[1]))
        return int.from_bytes(items[1][1], "big"), int.from_bytes(items[3][1], "big")
    except (IndexError, ValueError) as error:
        raise Unknown("clé privée illisible") from error


def rs256(pem, message):
    n, d = rsa_private_key(pem)
    size = (n.bit_length() + 7) // 8
    digest = bytes.fromhex("3031300d060960864801650304020105000420") + hashlib.sha256(message).digest()
    block = b"\x00\x01" + b"\xff" * (size - len(digest) - 3) + b"\x00" + digest
    return pow(int.from_bytes(block, "big"), d, n).to_bytes(size, "big")


# --- Cloudflare ------------------------------------------------------------------------------

def cloudflare_cost(secrets, today, fetch, failed):
    token, account = secret(secrets, "CLOUDFLARE_API_TOKEN"), secret(secrets, "CLOUDFLARE_ACCOUNT_ID")
    headers = {"Authorization": "Bearer " + token}
    costs, usage = {}, {}
    for month, first, end in months(today):
        query = urllib.parse.urlencode({"from": first.isoformat(), "to": (end - dt.timedelta(days=1)).isoformat()})
        base = f"{CLOUDFLARE_API}/accounts/{account}"
        status, _, raw = fetch("GET", f"{base}/billable/usage?{query}", headers, None)
        if status == 404:  # le billet d'annonce écrit /billable-usage, la référence /billable/usage
            status, _, raw = fetch("GET", f"{base}/billable-usage?{query}", headers, None)
        if status != 200:
            failed[month] = f"HTTP {status}"
            continue
        for row in json.loads(raw).get("result") or []:
            service = row.get("x_ProductFamilyName") or row.get("ChargeDescription") or "?"
            if row.get("BilledCost") is not None:
                key = (month, service, row.get("BillingCurrency") or "USD")
                costs[key] = costs.get(key, 0) + float(row["BilledCost"])
            if row.get("ConsumedQuantity") is not None:
                metric = row.get("x_BillableMetricName") or row.get("ChargeDescription") or service
                key = (month, metric, row.get("ConsumedUnit") or "?")
                usage[key] = usage.get(key, 0) + float(row["ConsumedQuantity"])
    return costs, usage


R2_QUERY = """query($account: string!, $start: Time!, $end: Time!) {
  viewer { accounts(filter: {accountTag: $account}) {
    operations: r2OperationsAdaptiveGroups(limit: 10000, filter: {datetime_geq: $start, datetime_leq: $end}) {
      sum { requests } dimensions { bucketName actionType } }
    storage: r2StorageAdaptiveGroups(limit: 10000, filter: {datetime_geq: $start, datetime_leq: $end}) {
      max { payloadSize metadataSize } dimensions { bucketName date } }
  } }
}"""


def cloudflare_r2(secrets, today, fetch, failed):
    token, account = secret(secrets, "CLOUDFLARE_API_TOKEN"), secret(secrets, "CLOUDFLARE_ACCOUNT_ID")
    headers = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
    lines = []
    for month, first, end in months(today):
        variables = {"account": account, "start": f"{first}T00:00:00Z",
                     "end": f"{end - dt.timedelta(days=1)}T23:59:59Z"}
        try:
            _, answer = call(fetch, "POST", CLOUDFLARE_API + "/graphql", headers,
                             json.dumps({"query": R2_QUERY, "variables": variables}).encode())
            if answer.get("errors"):
                raise Unknown("erreur GraphQL")
            data = answer["data"]["viewer"]["accounts"][0]
        except Unknown as error:  # un mois hors rétention ne doit pas masquer les autres
            failed[month] = str(error)
            continue
        if not data.get("operations") and not data.get("storage"):
            failed[month] = "réponse vide"
        operations, storage = {}, {}
        for row in data.get("operations") or []:
            action = row["dimensions"]["actionType"]
            kind = "A" if action in R2_CLASS_A else "B" if action in R2_CLASS_B else \
                "gratuit" if action in R2_FREE else "autre"
            key = (row["dimensions"]["bucketName"], kind)
            operations[key] = operations.get(key, 0) + row["sum"]["requests"]
        for row in data.get("storage") or []:
            bucket = row["dimensions"]["bucketName"]
            size = (row["max"].get("payloadSize") or 0) + (row["max"].get("metadataSize") or 0)
            storage[bucket] = storage.get(bucket, 0) + size
        days = (end - first).days
        lines += [line("finops_r2_operations", value, bucket=bucket, classe=kind, month=month)
                  for (bucket, kind), value in sorted(operations.items())]
        # Go-mois : moyenne sur les jours écoulés du pic de chaque jour.
        lines += [line("finops_r2_storage_gb_month", value / days / 1e9, bucket=bucket, month=month)
                  for bucket, value in sorted(storage.items())]
    return lines


# --- GitHub ----------------------------------------------------------------------------------

def github(secrets, today, fetch):
    headers = {"Authorization": "Bearer " + secret(secrets, "GITHUB_TOKEN"),
               "Accept": "application/vnd.github+json", "User-Agent": "finops",
               "X-GitHub-Api-Version": "2026-03-10"}
    user = urllib.parse.quote(secrets.get("GITHUB_USER") or "SmadjaPaul")
    costs, usage = {}, {}
    for month, first, _ in months(today):
        url = f"{GITHUB_API}/users/{user}/settings/billing/usage/summary?year={first.year}&month={first.month}"
        _, answer = call(fetch, "GET", url, headers)
        for row in answer.get("usageItems") or []:
            key = (month, row.get("product") or "?", "USD")
            costs[key] = costs.get(key, 0) + float(row["netAmount"])
            key = (month, row.get("sku") or "?", row.get("unitType") or "?")
            usage[key] = usage.get(key, 0) + float(row.get("grossQuantity") or 0)
    return costs, usage


# --- Oracle ----------------------------------------------------------------------------------

def oci_headers(secrets, method, url, body, now):
    parsed = urllib.parse.urlsplit(url)
    target = parsed.path + ("?" + parsed.query if parsed.query else "")
    signed = {
        "date": format_datetime(now, usegmt=True),
        "(request-target)": f"{method.lower()} {target}",
        "host": parsed.netloc,
        "content-length": str(len(body)),
        "content-type": "application/json",
        "x-content-sha256": base64.b64encode(hashlib.sha256(body).digest()).decode(),
    }
    signature = base64.b64encode(rs256(
        secret(secrets, "OCI_PRIVATE_KEY"),
        "\n".join(f"{name}: {value}" for name, value in signed.items()).encode())).decode()
    key_id = "/".join(secret(secrets, name) for name in
                      ("OCI_TENANCY_OCID", "OCI_USER_OCID", "OCI_KEY_FINGERPRINT"))
    authorization = (f'Signature version="1",keyId="{key_id}",algorithm="rsa-sha256",'
                     f'headers="{" ".join(signed)}",signature="{signature}"')
    del signed["(request-target)"]
    return {**signed, "authorization": authorization}


def oci(secrets, today, fetch):
    tenancy, region = secret(secrets, "OCI_TENANCY_OCID"), secret(secrets, "OCI_REGION")
    if not re.fullmatch(r"[a-z]+-[a-z]+-[0-9]", region):
        raise Unknown("région invalide")
    costs = {}
    for month, first, end in months(today):
        body = json.dumps({"tenantId": tenancy, "timeUsageStarted": f"{first}T00:00:00Z",
                           "timeUsageEnded": f"{end}T00:00:00Z", "granularity": "DAILY",
                           "queryType": "COST", "groupBy": ["service"]}).encode()
        page = ""
        for _ in range(20):
            url = f"https://usageapi.{region}.oci.oraclecloud.com/20200107/usage"
            if page:
                url += "?page=" + urllib.parse.quote(page, safe="")
            headers = oci_headers(secrets, "POST", url, body, dt.datetime.now(dt.timezone.utc))
            response_headers, answer = call(fetch, "POST", url, headers, body)
            for row in answer.get("items") or []:
                if row.get("computedAmount") is None:
                    continue
                key = (month, row.get("service") or "?", (row.get("currency") or "").strip() or "?")
                costs[key] = costs.get(key, 0) + float(row["computedAmount"])
            page = {name.lower(): value for name, value in response_headers.items()}.get("opc-next-page", "")
            if not page:
                break
    return costs, {}


# --- GCP (export de facturation BigQuery) ----------------------------------------------------

def google_token(settings, fetch):
    """Fédération d'identité, sans clé : jeton du ServiceAccount, STS, puis le compte lecteur."""
    exchange = {
        "grantType": "urn:ietf:params:oauth:grant-type:token-exchange",
        "audience": settings["GCP_AUDIENCE"],
        "scope": "https://www.googleapis.com/auth/cloud-platform",
        "requestedTokenType": "urn:ietf:params:oauth:token-type:access_token",
        "subjectTokenType": "urn:ietf:params:oauth:token-type:jwt",
        "subjectToken": settings["GCP_SUBJECT_TOKEN"],
    }
    json_type = {"Content-Type": "application/json"}
    _, federated = call(fetch, "POST", GOOGLE_STS_URL, json_type, json.dumps(exchange).encode())
    reader = urllib.parse.quote(settings["GCP_SERVICE_ACCOUNT"], safe="@")
    _, answer = call(
        fetch, "POST", f"{GOOGLE_IAM_API}/projects/-/serviceAccounts/{reader}:generateAccessToken",
        {**json_type, "Authorization": "Bearer " + federated["access_token"]},
        json.dumps({"scope": ["https://www.googleapis.com/auth/bigquery"], "lifetime": "600s"}).encode())
    return answer["accessToken"]


def gcp(settings, today, fetch):
    if not settings.get("GCP_SUBJECT_TOKEN"):
        raise Unknown("jeton absent")
    project, dataset = settings["GCP_PROJECT"], settings["GCP_DATASET"]
    token = google_token(settings, fetch)
    wanted = ", ".join(f"'{first:%Y%m}'" for _, first, _ in months(today))
    # Table joker : son nom porte l'identifiant du compte de facturation, absent de ce dépôt public.
    query = (
        "SELECT invoice.month, service.description, currency, "
        "SUM(cost) + SUM(IFNULL((SELECT SUM(c.amount) FROM UNNEST(credits) c), 0)) "
        f"FROM `{project}.{dataset}.gcp_billing_export_v1_*` WHERE invoice.month IN ({wanted}) GROUP BY 1, 2, 3")
    _, answer = call(
        fetch, "POST", f"{BIGQUERY_API}/projects/{urllib.parse.quote(project, safe='')}/queries",
        {"Authorization": "Bearer " + token, "Content-Type": "application/json"},
        # Plafond de 1 Gio facturé par passage : la requête échoue au lieu de coûter.
        json.dumps({"query": query, "useLegacySql": False, "timeoutMs": 45000,
                    "maximumBytesBilled": str(2 ** 30)}).encode())
    if not answer.get("jobComplete"):
        raise Unknown("requête non terminée")
    costs = {}
    for row in answer.get("rows") or []:
        month, service, currency, amount = (cell["v"] for cell in row["f"])
        costs[(f"{month[:4]}-{month[4:]}", service or "?", currency)] = float(amount)
    return costs, {}


# --- Assemblage ------------------------------------------------------------------------------

API_SOURCES = (("cloudflare", cloudflare_cost), ("oci", oci), ("github", github), ("gcp", gcp))


def to_eur(amount, currency, rates):
    rate = 1 if currency == "EUR" else rates.get(currency)
    return None if rate is None else amount * rate


def private_amounts(secrets, amounts):
    """Complète la liste publique avec FINOPS_MONTANTS_FIXES_JSON ; absente : tout reste inconnu.

    Forme : {"budgets_eur": {"ia": n}, "montants": [{"fournisseur": "...", "service": "...",
    "montant_mensuel": n, "devise": "EUR", "verifie_le": "AAAA-MM-JJ"}]}
    """
    budgets = dict(amounts["budgets_eur"])
    entries = {(e["fournisseur"], e["service"]): dict(e, montant_mensuel="inconnu") for e in amounts["montants"]}
    raw = secrets.get(KEY_PREFIX + "MONTANTS_FIXES_JSON", "").strip()
    if not raw:
        return budgets, list(entries.values()), "montant non saisi"
    try:
        private = json.loads(raw)
        for name, value in (private.get("budgets_eur") or {}).items():
            budgets.setdefault(name, float(value))
        for given in private.get("montants") or []:
            entry = entries[(given["fournisseur"], given["service"])]
            value = float(given["montant_mensuel"])
            checked = given.get("verifie_le")
            if checked:
                dt.date.fromisoformat(checked)
            entry.update(montant_mensuel=value, devise=given.get("devise") or entry["devise"], verifie_le=checked)
    except (ValueError, TypeError, KeyError, AttributeError):
        # Aucun contenu au journal : seulement le fait que la clé est illisible.
        return (dict(amounts["budgets_eur"]),
                [dict(e, montant_mensuel="inconnu") for e in amounts["montants"]], "montants illisibles")
    return budgets, list(entries.values()), "montant non saisi"


def platform_report(platforms, amounts, month):
    """Coût du mois par plateforme ; rend les lignes et l'alerte (ou None).

    `platforms` : {nom: [montant connu ou None, inconnu quelque part]}. Une part inconnue
    n'est pas comptée à zéro : la plateforme et le total sont dits partiels.
    """
    lines, partial, total, known = [], [], 0.0, False
    for name, budget in amounts["budgets_plateformes_eur"].items():
        amount, missing = platforms[name]
        lines.append(line("finops_platform_budget_eur", budget, platform=name, month=month))
        if missing:
            partial.append(name)
        if amount is not None:
            total, known = total + amount, True
            lines.append(line("finops_platform_month_eur", amount, platform=name,
                              complet="non" if missing else "oui", month=month))
    if known:
        lines.append(line("finops_platforms_total_eur", total,
                          complet="non" if partial else "oui", month=month))
    threshold = amounts["seuil_alerte_eur"]
    if not known or round(total, 2) <= threshold:
        return lines, None
    description = "Abonnements de modèles exclus. " + (
        f"Total PARTIEL : une part est inconnue pour {', '.join(partial)} ; le vrai total peut être plus haut."
        if partial else "Toutes les plateformes sont connues.")
    return lines, {
        "labels": {"alertname": "FinopsPlatformCostHigh", "severity": "warning", "namespace": "monitoring",
                   "automation": "human", "month": month},
        "annotations": {
            "summary": f"Coût {month} des plateformes : {total:.2f} EUR{' (partiel)' if partial else ''}, "
                       f"au-dessus de {threshold} EUR.",
            "description": description, "runbook_url": RUNBOOK_URL},
    }


def send_alert(alert, now, fetch=http):
    # Sans relevé suivant au-dessus du seuil, l'alerte s'éteint seule 30 h plus tard.
    body = json.dumps([dict(alert, endsAt=(now + dt.timedelta(hours=30)).strftime("%Y-%m-%dT%H:%M:%SZ"))]).encode()
    status, _, _ = fetch("POST", ALERTMANAGER_URL, {"Content-Type": "application/json"}, body)
    if status != 200:
        raise SystemExit(f"finops: alerte non envoyée, HTTP {status}")


def report(secrets, amounts, today, fetch=http, alerts=None):
    lines = []
    current = today.strftime("%Y-%m")
    rates = amounts["taux_vers_eur"]
    budgets, entries, missing = private_amounts(secrets, amounts)
    scopes = {name: {"total": 0.0, "known": 0, "unknown": 0}
              for name in dict.fromkeys([*budgets, *(entry["budget"] for entry in entries)])}

    platforms = {name: [None, False] for name in amounts["budgets_plateformes_eur"]}

    def platform_cost(name, amount):
        """Ajoute un montant connu d'une plateforme suivie ; None : une part est inconnue."""
        if name in platforms:
            if amount is None:
                platforms[name][1] = True
            else:
                platforms[name][0] = (platforms[name][0] or 0.0) + amount

    def status(provider, source, value, reason=""):
        lines.append(line("finops_source_status", 1, provider=provider, source=source, status=value,
                          reason=reason or "-"))

    def guarded(function):
        try:
            return function(secrets, today, fetch), ""
        except Unknown as error:
            return None, str(error)
        except Exception as error:  # une source cassée n'arrête pas les autres
            return None, type(error).__name__

    for provider, function in API_SOURCES:
        failed = {}
        if provider == "cloudflare":
            function = functools.partial(function, failed=failed)
        result, reason = guarded(function)
        reason = reason or failed.pop(current, "")
        for month, why in sorted(failed.items()):
            status(provider, f"coût {month}", "inconnu", why)
        costs, usage = result if result else ({}, {})
        for (month, service, currency), value in sorted(costs.items()):
            lines.append(line("finops_cost", value, provider=provider, service=service, month=month,
                              currency=currency, status="mesuré"))
        for (month, service, unit), value in sorted(usage.items()):
            lines.append(line("finops_usage", value, provider=provider, service=service, month=month,
                              unit=unit, status="mesuré"))
        converted = [to_eur(value, currency, rates)
                     for (month, _, currency), value in costs.items() if month == current]
        scope = scopes["plateforme"]
        if not reason and converted and None not in converted:
            scope["total"] += sum(converted)
            scope["known"] += 1
            status(provider, "coût", "mesuré")
            platform_cost(provider, sum(converted))
        else:
            platform_cost(provider, None)
            scope["unknown"] += 1
            status(provider, "coût", "inconnu", reason or ("devise sans taux" if converted else "réponse vide"))

    failed = {}
    r2, reason = guarded(functools.partial(cloudflare_r2, failed=failed))
    lines += r2 or []
    reason = reason or failed.pop(current, "")
    status("cloudflare", "r2", "inconnu" if reason else "mesuré", reason)
    for month, why in sorted(failed.items()):
        status("cloudflare", f"r2 {month}", "inconnu", why)

    for entry in entries:
        scope = scopes[entry["budget"]]
        value = entry["montant_mensuel"]
        converted = None if value == "inconnu" else to_eur(value, entry["devise"], rates)
        if converted is None:
            scope["unknown"] += 1
            platform_cost(entry["fournisseur"], None)
            status(entry["fournisseur"], entry["service"], "inconnu", missing)
            continue
        scope["total"] += converted
        scope["known"] += 1
        status(entry["fournisseur"], entry["service"], "saisi")
        platform_cost(entry["fournisseur"], converted)
        lines.append(line("finops_cost", value, provider=entry["fournisseur"], service=entry["service"],
                          month=current, currency=entry["devise"], status="saisi"))
        if entry.get("verifie_le"):
            age = (today - dt.date.fromisoformat(entry["verifie_le"])).days
            lines.append(line("finops_amount_age_days", age, provider=entry["fournisseur"],
                              service=entry["service"]))

    for name, scope in scopes.items():
        if name in budgets:
            lines.append(line("finops_budget_eur", budgets[name], scope=name, month=current))
        lines.append(line("finops_unknown_sources", scope["unknown"], scope=name, month=current))
        if scope["known"]:  # sans aucune source connue, pas de total : jamais 0
            lines.append(line("finops_total_eur", scope["total"], scope=name, month=current))
    platform_lines, alert = platform_report(platforms, amounts, current)
    if alert and alerts is not None:
        alerts.append(alert)
    return lines + platform_lines


def read_secrets(directory):
    """Le Secret monté : un fichier par clé Doppler ; dossier vide tant qu'aucune clé n'existe."""
    path = Path(directory)
    return {entry.name: entry.read_text() for entry in path.glob(KEY_PREFIX + "*") if entry.is_file()}


def read_settings(secrets_directory, environment):
    """Clés Doppler montées, réglages GCP_* (non secrets) et jeton projeté du ServiceAccount."""
    settings = read_secrets(secrets_directory)
    settings.update({name: value for name, value in environment.items() if name.startswith("GCP_")})
    token = Path(settings.get("GCP_TOKEN_FILE", ""))
    if token.is_file():
        settings["GCP_SUBJECT_TOKEN"] = token.read_text().strip()
    return settings


def main():
    amounts = json.loads(Path(sys.argv[1]).read_text())
    now = dt.datetime.now(dt.timezone.utc)
    alerts = []
    print("\n".join(report(read_settings(sys.argv[2], os.environ), amounts, now.date(), alerts=alerts)), flush=True)
    for alert in alerts:
        send_alert(alert, now)


if __name__ == "__main__":
    main()
