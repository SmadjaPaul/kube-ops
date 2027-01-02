"""Cas hors ligne des fonctions pures du relais et du gouverneur (PRD-236), joues par simplelogin-relais-test.sh."""
import email
import sys
import unittest

sys.path.insert(0, "k8s/applications/tools/simplelogin/base/relais-scripts")
import gouverneur  # noqa: E402
import reconcile  # noqa: E402
import relais  # noqa: E402


def msg(**headers):
    m = email.message.EmailMessage()
    for k, v in headers.items():
        m[k.replace("_", "-")] = v
    m.set_content("x")
    return m


class Relais(unittest.TestCase):
    def test_enveloppe_prioritaire(self):
        m = msg(X_Original_To="Shop@al.smadja.dev", To="autre@exemple.org")
        self.assertEqual(relais.recipients(m, "al.smadja.dev", "relais@al.smadja.dev"), ["shop@al.smadja.dev"])

    def test_repli_sur_to(self):
        m = msg(To="Moi <a1@al.smadja.dev>, x@exemple.org")
        self.assertEqual(relais.recipients(m, "al.smadja.dev", "relais@al.smadja.dev"), ["a1@al.smadja.dev"])

    def test_boite_du_relais_exclue(self):
        m = msg(Delivered_To="relais@al.smadja.dev", To="a2@al.smadja.dev")
        self.assertEqual(relais.recipients(m, "al.smadja.dev", "relais@al.smadja.dev"), ["a2@al.smadja.dev"])

    def test_aucun_destinataire(self):
        self.assertEqual(relais.recipients(msg(To="x@exemple.org"), "al.smadja.dev", "relais@al.smadja.dev"), [])

    def test_expediteur(self):
        self.assertEqual(relais.envelope_sender(msg(Return_Path="<b@x.org>")), "b@x.org")
        self.assertEqual(relais.envelope_sender(msg()), "<>")
        self.assertEqual(relais.envelope_sender(msg(From="Po <po@exemple.org>")), "po@exemple.org")
        self.assertEqual(relais.envelope_sender(msg(Return_Path="<b@x.org>", From="c@x.org")), "b@x.org")

    def test_expediteur_automatique_reste_vide(self):
        repondre = ["reply+abc@al.smadja.dev"]
        self.assertEqual(relais.envelope_sender(msg(From="po@exemple.org"), repondre), "po@exemple.org")
        self.assertEqual(relais.envelope_sender(msg(From="MAILER-DAEMON@x.org"), repondre), "<>")
        self.assertEqual(relais.envelope_sender(msg(From="po@exemple.org", Auto_Submitted="auto-replied"), repondre), "<>")
        self.assertEqual(relais.envelope_sender(msg(From="po@exemple.org"), ["bounce+abc@al.smadja.dev"]), "<>")
        self.assertEqual(relais.envelope_sender(msg(From="po@exemple.org"), ["sl+abc@al.smadja.dev"]), "<>")
        m = msg(From="po@exemple.org")
        m.replace_header("Content-Type", "multipart/report")
        self.assertEqual(relais.envelope_sender(m, repondre), "<>")


class Reconcile(unittest.TestCase):
    def test_applique_par_le_cronjob(self):
        import os
        txt = open(os.path.join(os.path.dirname(__file__), "../../k8s/applications/tools/simplelogin/base/reconcile.yaml")).read()
        self.assertIn('{name: RECONCILE_APPLY, value: "1"}', txt)
        self.assertIn("suspend: false", txt)
        self.assertNotIn("--apply", txt.split("args:")[1].split("\n")[0])  # un seul interrupteur : la variable

    def test_membre_enum_normalise(self):
        class E:  # imite un membre Enum de SimpleLogin
            def __init__(self, value):
                self.value = value
        rows = [{"id": 1, "disabled": False, "random_alias_suffix": E(1), "alias_generator": E(2)}]
        self.assertEqual(reconcile.plan(rows), [(1, "alias_generator", 2, 1)])

    def test_compte_conforme_sans_changement(self):
        rows = [{"id": 1, "disabled": False, "random_alias_suffix": 1, "alias_generator": 1}]
        self.assertEqual(reconcile.plan(rows), [])

    def test_compte_different_corrige(self):
        rows = [{"id": 2, "disabled": False, "random_alias_suffix": 0, "alias_generator": 1}]
        self.assertEqual(reconcile.plan(rows), [(2, "random_alias_suffix", 0, 1)])

    def test_essai_premium_prolonge(self):
        import datetime
        ok = {"random_alias_suffix": 1, "alias_generator": 1}
        soon = datetime.datetime(2027, 1, 9)
        self.assertEqual(reconcile.plan([{"id": 1, "disabled": False, **ok, "trial_end": soon}]),
                         [(1, "trial_end", soon.isoformat(), reconcile.TRIAL_UNTIL.isoformat())])
        self.assertEqual(reconcile.plan([{"id": 2, "disabled": False, **ok, "trial_end": None}]),
                         [(2, "trial_end", None, reconcile.TRIAL_UNTIL.isoformat())])

    def test_essai_deja_prolonge_ou_lifetime_sans_changement(self):
        import datetime
        ok = {"random_alias_suffix": 1, "alias_generator": 1}
        self.assertEqual(reconcile.plan([{"id": 1, "disabled": False, **ok, "trial_end": reconcile.TRIAL_UNTIL}]), [])
        aware = datetime.datetime(2099, 12, 31, tzinfo=datetime.timezone.utc)
        self.assertEqual(reconcile.plan([{"id": 2, "disabled": False, **ok, "trial_end": aware}]), [])
        self.assertEqual(reconcile.plan([{"id": 3, "disabled": False, **ok, "trial_end": None, "lifetime": True}]), [])

    def test_compte_desactive_ignore(self):
        rows = [{"id": 3, "disabled": True, "random_alias_suffix": 0, "alias_generator": 2}]
        self.assertEqual(reconcile.plan(rows), [])


class Archive(unittest.TestCase):
    class Imap:
        def __init__(self, copy):
            self.calls, self.copy = [], copy

        def uid(self, *args):
            self.calls.append(args)
            return (self.copy, [b""])

    def test_copie_reussie_supprime(self):
        imap = self.Imap("OK")
        self.assertTrue(relais.archive(imap, b"7", "Traites"))
        self.assertEqual(imap.calls[-1][0:2], ("STORE", b"7"))

    def test_copie_refusee_ne_supprime_pas(self):
        imap = self.Imap("NO")
        self.assertFalse(relais.archive(imap, b"7", "Traites"))
        self.assertTrue(all(c[0] != "STORE" for c in imap.calls))


class Gouverneur(unittest.TestCase):
    def test_budget(self):
        self.assertEqual(gouverneur.budget(20), 14)
        self.assertEqual(gouverneur.budget(100), 70)
        self.assertEqual(gouverneur.budget(20, override="5"), 5)
        self.assertEqual(gouverneur.budget(1), 1)

    def test_alerte(self):
        self.assertEqual(gouverneur.alert_level(15, 20), "ok")
        self.assertEqual(gouverneur.alert_level(16, 20), "alerte")

    def test_attente(self):
        self.assertEqual(gouverneur.next_delay(0), 60)
        self.assertEqual(gouverneur.next_delay(99), 21600)


if __name__ == "__main__":
    unittest.main()
