"""PLT-1133 : le relevé des coûts sur des réponses d'exemple. Aucun appel réseau."""

import datetime as dt
import importlib.util
import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "k8s/infrastructure/monitoring/finops"
spec = importlib.util.spec_from_file_location("finops", SOURCE / "finops.py")
finops = importlib.util.module_from_spec(spec)
spec.loader.exec_module(finops)

TODAY = dt.date(2026, 12, 27)
AMOUNTS = json.loads((SOURCE / "montants.json").read_text())
# Clé jetable, générée à chaque passage.
KEY = subprocess.run(["openssl", "genrsa", "2048"], check=True, capture_output=True, text=True).stdout


def secrets():
    return {"FINOPS_" + name: value for name, value in {
        "CLOUDFLARE_API_TOKEN": "jeton-factice", "CLOUDFLARE_ACCOUNT_ID": "compte",
        "GITHUB_TOKEN": "jeton-factice", "OCI_TENANCY_OCID": "ocid1.tenancy.x",
        "OCI_USER_OCID": "ocid1.user.x", "OCI_KEY_FINGERPRINT": "aa:bb", "OCI_PRIVATE_KEY": KEY,
        "OCI_REGION": "eu-paris-1",
    }.items()} | GCP


GCP = {"GCP_SUBJECT_TOKEN": "jeton-projete-factice", "GCP_AUDIENCE": "//iam.googleapis.com/factice",
       "GCP_SERVICE_ACCOUNT": "lecteur@projet.invalid", "GCP_PROJECT": "projet", "GCP_DATASET": "jeu"}


def ok(body, headers=None):
    return 200, headers or {}, json.dumps(body).encode()


def fake(method, url, headers, body=None):
    if "billable/usage" in url:
        return ok({"success": True, "result": [{
            "BilledCost": 1.5, "BillingCurrency": "USD", "x_ProductFamilyName": "R2",
            "ConsumedQuantity": 10, "ConsumedUnit": "Requests", "x_BillableMetricName": "R2 Class B"}]})
    if url.endswith("/graphql"):
        return ok({"data": {"viewer": {"accounts": [{
            "operations": [
                {"sum": {"requests": 3}, "dimensions": {"bucketName": "b", "actionType": "PutObject"}},
                {"sum": {"requests": 7}, "dimensions": {"bucketName": "b", "actionType": "GetObject"}},
                {"sum": {"requests": 2}, "dimensions": {"bucketName": "b", "actionType": "Nouvelle"}}],
            "storage": [{"max": {"payloadSize": 27e9, "metadataSize": 0},
                         "dimensions": {"bucketName": "b", "date": "2026-12-01"}}]}]}}})
    if "usageapi." in url:
        if "page=" in url:
            return ok({"items": [{"service": "Compute", "computedAmount": 0.5, "currency": "EUR"}]})
        return ok({"items": [{"service": "Compute", "computedAmount": 0.25, "currency": "EUR"}]},
                  {"Opc-Next-Page": "suite"})
    if "usage/summary" in url:
        return ok({"usageItems": [{"product": "actions", "sku": "actions_linux", "unitType": "minutes",
                                   "grossQuantity": 100, "netAmount": 2}]})
    if url == finops.GOOGLE_STS_URL:
        assert json.loads(body)["subjectToken"] == "jeton-projete-factice"
        return ok({"access_token": "federe-factice"})
    if url.endswith(":generateAccessToken"):
        assert headers["Authorization"] == "Bearer federe-factice"
        return ok({"accessToken": "lecteur-factice"})
    if "bigquery" in url:
        assert "`projet.jeu.gcp_billing_export_v1_*`" in json.loads(body)["query"]
        return ok({"jobComplete": True, "rows": [
            {"f": [{"v": "202612"}, {"v": "Cloud Run"}, {"v": "EUR"}, {"v": "0.1"}]}]})
    raise AssertionError("hôte inattendu : " + url)


class Collecte(unittest.TestCase):
    def test_sans_jeton_tout_est_inconnu_et_rien_n_est_zero(self):
        def refuse(*_):
            raise AssertionError("aucun appel sans jeton")

        lines = finops.report({}, AMOUNTS, TODAY, refuse)
        self.assertFalse([x for x in lines if x.startswith(("finops_cost", "finops_total_eur"))])
        states = [x for x in lines if x.startswith("finops_source_status")]
        self.assertEqual(len(states), 5 + len(AMOUNTS["montants"]))
        self.assertTrue(all('status="inconnu"' in x for x in states))

    def test_reponses_d_exemple(self):
        lines = finops.report(secrets(), AMOUNTS, TODAY, fake)
        text = "\n".join(lines)
        for expected in (
            'finops_cost{provider="cloudflare",service="R2",month="2026-12",currency="USD",status="mesuré"} 1.5',
            'finops_cost{provider="oci",service="Compute",month="2026-12",currency="EUR",status="mesuré"} 0.75',
            'finops_cost{provider="github",service="actions",month="2026-10",currency="USD",status="mesuré"} 2',
            'finops_cost{provider="gcp",service="Cloud Run",month="2026-12",currency="EUR",status="mesuré"} 0.1',
            'finops_r2_operations{bucket="b",classe="A",month="2026-12"} 3',
            'finops_r2_operations{bucket="b",classe="B",month="2026-12"} 7',
            'finops_r2_operations{bucket="b",classe="autre",month="2026-12"} 2',
            'finops_r2_storage_gb_month{bucket="b",month="2026-12"} 1',
            'finops_unknown_sources{scope="plateforme",month="2026-12"} 5',
        ):
            self.assertIn(expected, lines)
        # 1,5 USD x 0,86 + 0,75 + 2 USD x 0,86 + 0,1
        self.assertIn('finops_total_eur{scope="plateforme",month="2026-12"} 3.86', lines)
        self.assertNotIn('finops_total_eur{scope="ia"', text)
        self.assertNotIn("jeton-factice", text)
        self.assertNotIn("PRIVATE KEY", text)

    def test_erreur_et_montant_nul_de_reponse_restent_inconnus(self):
        def broken(method, url, headers, body=None):
            if "usageapi." in url:
                return ok({"items": [{"service": "Compute", "computedAmount": None}]})
            return 403, {}, b""

        lines = finops.report(secrets(), AMOUNTS, TODAY, broken)
        self.assertFalse([x for x in lines if x.startswith("finops_cost")])
        self.assertIn('finops_source_status{provider="oci",source="coût",status="inconnu",reason="réponse vide"} 1', lines)
        self.assertIn('finops_source_status{provider="github",source="coût",status="inconnu",reason="HTTP 403"} 1', lines)

    def test_le_depot_public_ne_porte_aucun_montant(self):
        self.assertEqual(AMOUNTS["budgets_eur"], {"plateforme": 20})
        self.assertFalse([e for e in AMOUNTS["montants"] if "montant_mensuel" in e])

    def test_montants_prives(self):
        private = {"budgets_eur": {"ia": 99, "plateforme": 1}, "montants": [
            {"fournisseur": "claude", "service": "abonnement", "montant_mensuel": 18, "verifie_le": "2026-12-20"}]}
        lines = finops.report({"FINOPS_MONTANTS_FIXES_JSON": json.dumps(private)}, AMOUNTS, TODAY, fake)
        self.assertIn('finops_total_eur{scope="ia",month="2026-12"} 18', lines)
        self.assertIn('finops_budget_eur{scope="ia",month="2026-12"} 99', lines)
        self.assertIn('finops_budget_eur{scope="plateforme",month="2026-12"} 20', lines)
        self.assertIn('finops_amount_age_days{provider="claude",service="abonnement"} 7', lines)

    def test_montants_prives_illisibles(self):
        for raw in ("{", "[1]", '{"montants": [{"fournisseur": "secret-x", "service": "y"}]}'):
            lines = finops.report({"FINOPS_MONTANTS_FIXES_JSON": raw}, AMOUNTS, TODAY, fake)
            self.assertIn('finops_source_status{provider="claude",source="abonnement",status="inconnu",'
                          'reason="montants illisibles"} 1', lines)
            self.assertFalse([x for x in lines if x.startswith(("finops_cost", "finops_total_eur"))])
            self.assertNotIn("secret-x", "\n".join(lines))

    def test_mois_cloudflare_en_echec(self):
        def fetch(failing):
            def answer(method, url, headers, body=None):
                if "billable" in url and f"from={failing}-01" in url:
                    return 500, {}, b""
                if url.endswith("/graphql") and json.loads(body)["variables"]["start"].startswith(failing):
                    return 500, {}, b""
                return fake(method, url, headers, body)
            return answer

        for failing, source, expected in (("2026-12", "r2", "inconnu"), ("2026-11", "r2 2026-11", "inconnu")):
            lines = finops.report(secrets(), AMOUNTS, TODAY, fetch(failing))
            self.assertIn(f'finops_source_status{{provider="cloudflare",source="{source}",'
                          f'status="{expected}",reason="HTTP 500"}} 1', lines)
            cost = "coût" if failing == "2026-12" else f"coût {failing}"
            self.assertIn(f'finops_source_status{{provider="cloudflare",source="{cost}",'
                          'status="inconnu",reason="HTTP 500"} 1', lines)
            self.assertTrue([x for x in lines if x.startswith("finops_r2_operations")])
            current_r2 = 'source="r2",status="mesuré"'
            self.assertEqual(any(current_r2 in x for x in lines), failing != "2026-12")

    def test_grands_nombres_sans_exposant(self):
        self.assertEqual(finops.line("finops_usage", 12345678, unit="x"), 'finops_usage{unit="x"} 12345678')
        self.assertEqual(finops.line("finops_usage", 0.0000004, unit="x"), 'finops_usage{unit="x"} 0')
        self.assertEqual(finops.line("finops_usage", 3.86, unit="x"), 'finops_usage{unit="x"} 3.86')

    def test_signature_identique_a_openssl(self):
        with tempfile.TemporaryDirectory() as work:
            key, message = Path(work, "k.pem"), Path(work, "m")
            key.write_text(KEY)
            message.write_bytes(b"message")
            pkcs1 = subprocess.run(["openssl", "rsa", "-in", str(key), "-traditional"],
                                   capture_output=True, text=True).stdout or KEY
            expected = subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(key), str(message)],
                                      check=True, capture_output=True).stdout
        for pem in (KEY, pkcs1, KEY + "OCI_API_KEY\n"):
            self.assertEqual(finops.rs256(pem, b"message"), expected)

    def test_cronjob_et_reglages_gcp(self):
        manifest = (SOURCE / "cronjob.yaml").read_text()
        audience = re.search(r"audience: (\S+)", manifest).group(1)
        self.assertIn("{name: GCP_AUDIENCE, value: %s}" % audience, manifest)
        for name in GCP:
            if name != "GCP_SUBJECT_TOKEN":
                self.assertIn("name: %s," % name, manifest)
        with tempfile.TemporaryDirectory() as work:
            token = Path(work, "token")
            token.write_text("jeton\n")
            settings = finops.read_settings(work, {"GCP_TOKEN_FILE": str(token), "HOME": "/x"})
        self.assertEqual(settings["GCP_SUBJECT_TOKEN"], "jeton")
        self.assertNotIn("HOME", settings)

    def releve(self, oracle_eur, amounts=AMOUNTS, private=None):
        """Seul Oracle répond ; les autres plateformes restent inconnues."""
        def fetch(method, url, headers, body=None):
            if "usageapi." in url:
                return ok({"items": [{"service": "Compute", "computedAmount": oracle_eur, "currency": "EUR"}]})
            if url.endswith("sts.googleapis.com/v1/token") or "cloudflare" in url or "github" in url:
                return 403, {}, b""
            raise AssertionError("hôte inattendu : " + url)

        settings = secrets() | ({"FINOPS_MONTANTS_FIXES_JSON": json.dumps(private)} if private else {})
        alerts = []
        return finops.report(settings, amounts, TODAY, fetch, alerts=alerts), alerts

    def test_alerte_sonne_a_15_01_et_se_tait_a_15(self):
        lines, alerts = self.releve(15)
        self.assertIn('finops_platforms_total_eur{complet="non",month="2026-12"} 15', lines)
        self.assertEqual(alerts, [])
        lines, alerts = self.releve(15.01)
        self.assertEqual([a["labels"]["alertname"] for a in alerts], ["FinopsPlatformCostHigh"])
        self.assertIn("15.01 EUR (partiel)", alerts[0]["annotations"]["summary"])
        for name in ("cloudflare", "gcp", "github"):
            self.assertIn(name, alerts[0]["annotations"]["description"])
            # Inconnu n'est pas zéro : aucune ligne de coût pour cette plateforme.
            self.assertFalse([x for x in lines if x.startswith(f'finops_platform_month_eur{{platform="{name}"')])
        self.assertIn('finops_platform_month_eur{platform="oci",complet="oui",month="2026-12"} 15.01', lines)
        for name, budget in (("cloudflare", 10), ("gcp", 2), ("github", 0), ("oci", 0)):
            self.assertIn(f'finops_platform_budget_eur{{platform="{name}",month="2026-12"}} {budget}', lines)

    def test_abonnements_de_modeles_hors_du_total(self):
        private = {"montants": [{"fournisseur": "claude", "service": "abonnement", "montant_mensuel": 500}]}
        self.assertEqual(self.releve(1, private=private)[1], [])

    def test_alerte_complete_et_envoi(self):
        amounts = AMOUNTS | {"budgets_plateformes_eur": {"oci": 0}}
        alerts = self.releve(16, amounts=amounts)[1]
        self.assertNotIn("PARTIEL", alerts[0]["annotations"]["description"])
        sent = []

        def fetch(method, url, headers, body=None):
            sent.append((method, url, json.loads(body)))
            return 200, {}, b""

        finops.send_alert(alerts[0], dt.datetime(2026, 12, 27, 4, 10, tzinfo=dt.timezone.utc), fetch)
        self.assertEqual(sent[0][:2], ("POST", finops.ALERTMANAGER_URL))
        self.assertEqual(sent[0][2][0]["endsAt"], "2026-12-28T10:10:00Z")
        with self.assertRaises(SystemExit):
            finops.send_alert(alerts[0], dt.datetime.now(dt.timezone.utc), lambda *_: (500, {}, b""))

    def test_alerte_routee_et_sortie_ouverte(self):
        values = (ROOT / "k8s/infrastructure/monitoring/prometheus-stack/values.yaml").read_text()
        self.assertIn("matchers: ['alertname = FinopsPlatformCostHigh']", values)
        policy = (SOURCE / "networkpolicy.yaml").read_text()
        self.assertIn("k8s:app.kubernetes.io/name: alertmanager", policy)
        self.assertIn('port: "9093"', policy)

    def test_signature_oracle(self):
        headers = finops.oci_headers(secrets(), "POST", "https://usageapi.eu-paris-1.oci.oraclecloud.com/20200107/usage",
                                     b"{}", dt.datetime(2026, 12, 27, tzinfo=dt.timezone.utc))
        self.assertEqual(headers["content-length"], "2")
        self.assertIn('headers="date (request-target) host content-length content-type x-content-sha256"',
                      headers["authorization"])

    def test_le_tableau_ne_lit_que_des_mesures_emises(self):
        dashboard = (ROOT / "k8s/infrastructure/monitoring/prometheus-stack/grafana-finops.yaml").read_text()
        used = set(re.findall(r'\^(finops_[a-z0-9_]+)', dashboard))
        self.assertTrue(used)
        self.assertLessEqual(used, set(finops.METRICS))

    def test_chaque_hote_est_dans_la_politique_de_sortie(self):
        code = (SOURCE / "finops.py").read_text().replace("https://www.googleapis.com/auth/", "")
        policy = (SOURCE / "networkpolicy.yaml").read_text()
        # www.googleapis.com/auth/... est le nom d'une portée OAuth, pas un hôte appelé.
        for host in re.findall(r'https://([a-z0-9.-]+\.[a-z]+)', code):
            self.assertIn(host, policy)
        self.assertIn('matchPattern: "usageapi.*.oci.oraclecloud.com"', policy)


if __name__ == "__main__":
    unittest.main()
