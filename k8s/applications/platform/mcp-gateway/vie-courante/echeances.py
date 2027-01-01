#!/usr/bin/env python3
"""Échéances de santé, de voiture, d'objets (PRD-243, 244, 245) et de micro-entreprise (PRD-164). Calcul seul : aucun réseau, aucun fichier écrit.

Usage : echeances.py sante|voiture|objet|freelance [--jour AAAA-MM-JJ] < fiche.json
Sortie : {"echeances": [...], "a_completer": [...]}. Chaque échéance porte `tache`, prête pour `createTask` de Vikunja.
Les règles viennent des pages citées (lues le 31/12/2026 ; micro-entreprise : 01/01/2027). Une fréquence sans source n'est jamais inventée.
Ce n'est pas un avis médical : un professionnel de santé confirme.
"""
import argparse
import calendar
import datetime as dt
import json
import re
import sys
import unicodedata

BILAN = "https://sante.gouv.fr/prevention-en-sante/preserver-sa-sante/mon-bilan-prevention-les-rendez-vous-sante-aux-ages-cles-de-la-vie/article/mon-bilan-prevention-en-quoi-ca-consiste"
VACCINS = "https://www.sante.fr/vaccinations-adultes-20-64-ans"
VACCINS_65 = "https://www.pour-les-personnes-agees.gouv.fr/preserver-son-autonomie/preserver-son-autonomie-et-sa-sante/vaccination-un-geste-simple-pour-se-proteger"
DEPISTAGES = "https://www.sante.fr/agir-pour-ma-sante/depistages-organises"
COL = "https://www.sante.fr/node/1134912"
CONTROLE = "https://www.service-public.gouv.fr/particuliers/vosdroits/F33354"
CA3 = "https://entreprendre.service-public.gouv.fr/vosdroits/F23566"
FIN_RSI = "https://entreprendre.service-public.gouv.fr/actualites/A19171"
URSSAF = "https://entreprendre.service-public.gouv.fr/vosdroits/F23257"
CFE = "https://entreprendre.service-public.gouv.fr/vosdroits/F23547"
REVENUS = "https://entreprendre.service-public.gouv.fr/vosdroits/F36244"
EFACTURE = "https://entreprendre.service-public.gouv.fr/actualites/A15683"
MOIS = "janvier février mars avril mai juin juillet août septembre octobre novembre décembre".split()
JOUR = dt.timedelta(days=1)


def jour(texte):
    return dt.date.fromisoformat(texte)


def plus_mois(d, n):
    m = d.month - 1 + n
    a, m = d.year + m // 12, m % 12 + 1
    return dt.date(a, m, min(d.day, calendar.monthrange(a, m)[1]))


def ans(d, n):
    return plus_mois(d, 12 * n)


def repere(*mots):
    plat = unicodedata.normalize("NFKD", ":".join(mots)).encode("ascii", "ignore").decode().lower()
    return "echeance:" + re.sub(r"[^a-z0-9:]+", "-", plat).strip("-")


class Registre:
    def __init__(self, aujourdhui):
        self.auj, self.echeances, self.a_completer = aujourdhui, [], []

    def pose(self, cle, titre, date, source, debut=None, note="", rappel=14, tous_les=None, faire_le=None, glissante=False):
        """`glissante` : date comptée depuis aujourd'hui, à ne jamais reporter sur une tâche déjà posée."""
        statut = "en_retard" if date < self.auj else "ouverte" if debut and debut <= self.auj else "a_venir"
        texte = "\n".join(x for x in (note, f"Source : {source}", f"Repère : {cle}") if x)
        tache = {"title": titre, "description": texte, "due_date": f"{faire_le or date}T08:00:00Z",
                 "reminders": [{"relative_to": "due_date", "relative_period": -86400 * rappel}]}
        if tous_les:  # compté depuis le jour où l'entretien est fait
            tache.update(repeat_after=86400 * tous_les, repeat_mode=2)
        self.echeances.append({"repere": cle, "titre": titre, "debut": debut and str(debut), "echeance": str(date),
                               "statut": statut, "glissante": glissante, "source": source, "tache": tache})

    def demande(self, sujet, question, source=""):
        self.a_completer.append({"sujet": sujet, "question": question, "source": source})

    def rendu(self):
        self.echeances.sort(key=lambda e: e["echeance"])
        return {"echeances": self.echeances, "a_completer": self.a_completer}


def sante(f, r):
    """`dernieres` : dates connues. Clé absente = inconnue, donc une question ; `null` = jamais fait."""
    ne, der = jour(f["naissance"]), f.get("dernieres", {})
    age = lambda n: ans(ne, n)  # noqa: E731

    def date_de(cle):
        return jour(der[cle]) if der.get(cle) else None

    bilan = date_de("bilan")
    for a, b in ((18, 25), (45, 50), (60, 65), (70, 75)):
        debut, fin = age(a), age(b + 1) - JOUR
        if fin < r.auj or (bilan and debut <= bilan <= fin):
            continue
        r.pose(repere("sante", "bilan", str(a)), f"Mon bilan prévention ({a}-{b} ans)", fin, BILAN, debut,
               f"Gratuit, avec un médecin, une sage-femme, un infirmier ou un pharmacien. Possible jusqu'au {fin:%d/%m/%Y}.",
               rappel=30, faire_le=min(max(debut, r.auj) + 90 * JOUR, fin), glissante=debut < r.auj)
        break

    # Rappels dTcaP à âge fixe : 25, 45, 65 ans, puis tous les 10 ans.
    ages = [25, 45, *range(65, 126, 10)]
    passes = [a for a in ages if age(a) <= r.auj]
    if passes:
        a, vaccin = passes[-1], date_de("dtcap")
        if "dtcap" not in der:
            r.demande("dtcap", f"Date du dernier rappel diphtérie-tétanos-polio-coqueluche ? Un rappel est prévu à {a} ans.", VACCINS)
        elif vaccin is None or vaccin < age(a):
            r.pose(repere("sante", "dtcap", str(a)), f"Rappel dTcaP des {a} ans", age(a), VACCINS, age(a),
                   "Aucun rappel connu depuis cet âge : à vérifier avec un professionnel de santé.")
    a = next((a for a in ages if age(a) > r.auj), None)
    if a:
        r.pose(repere("sante", "dtcap", str(a)), f"Rappel dTcaP des {a} ans", age(a), VACCINS, rappel=30)

    for cle, titre, a in (("pneumocoque", "Vaccin pneumocoque (une dose)", 65), ("zona", "Vaccin zona (deux doses à deux mois)", 65),
                          ("vrs", "Vaccin VRS (une dose)", 75)):
        if age(a) <= r.auj:
            if cle not in der:
                r.demande(cle, f"{titre} : déjà fait, et quand ? Recommandé à partir de {a} ans.", VACCINS_65)
            elif der[cle] is None:
                r.pose(repere("sante", cle), titre, r.auj, VACCINS_65, age(a), glissante=True)
    if age(65) <= r.auj < age(75) and "vrs" not in der:
        r.demande("vrs", "Une maladie respiratoire chronique ou cardiaque ? Le vaccin VRS est alors recommandé dès 65 ans : en parler au médecin.", VACCINS_65)
    if age(80) <= dt.date(r.auj.year + 1, 6, 20):
        vu = date_de("covid")
        an = r.auj.year + (r.auj > dt.date(r.auj.year, 6, 20) or (vu is not None and vu >= dt.date(r.auj.year, 3, 1)))
        if age(80) <= dt.date(an, 6, 20):
            r.pose(repere("sante", "covid-printemps", str(an)), f"Vaccin Covid-19 (printemps {an})", dt.date(an, 6, 20), VACCINS_65,
                   dt.date(an, 3, 20), "Dose de printemps dès 80 ans ; la date d'ouverture de la campagne est à vérifier.", rappel=70)
    if age(65) <= dt.date(r.auj.year, 12, 31):
        for cle, titre in (("grippe", "Vaccin grippe"), ("covid", "Vaccin Covid-19")):
            vu = date_de(cle)
            an = r.auj.year + (vu is not None and vu >= dt.date(r.auj.year, 9, 1))
            r.pose(repere("sante", cle, str(an)), f"{titre} (automne {an})", dt.date(an, 12, 20), VACCINS_65, dt.date(an, 10, 1),
                   "Une dose chaque automne ; la date d'ouverture de la campagne est à vérifier.", rappel=70)

    def depistage(cle, titre, a, b, suivante, source):
        fin = age(b + 1) - JOUR
        if not age(a) - 365 * JOUR <= r.auj <= fin:
            return
        if cle not in der and age(a) <= r.auj:
            r.demande(cle, f"{titre} : date du dernier ? Prévu de {a} à {b} ans.", source)
            return
        vu = date_de(cle)
        prochaine = max(suivante(vu), age(a)) if vu else max(age(a), r.auj)
        if prochaine <= fin:
            r.pose(repere("sante", cle), titre, prochaine, source, note="Hors antécédent ou symptôme : sinon, suivre l'avis du médecin.", rappel=30,
                   glissante=not vu and prochaine == r.auj)

    depistage("colorectal", "Dépistage du cancer colorectal (tous les 2 ans)", 50, 74, lambda d: ans(d, 2), DEPISTAGES)
    if "sein" in f.get("depistages", []):
        depistage("sein", "Mammographie de dépistage (tous les 2 ans)", 50, 74, lambda d: ans(d, 2), DEPISTAGES)
    if "col" in f.get("depistages", []):
        def suite_col(d):
            if f.get("col_examen") not in ("hpv", "cytologie"):
                raise ValueError("col_examen : hpv ou cytologie")
            if f["col_examen"] == "hpv":
                return ans(d, 5)
            un_an = ans(d, 1)
            return un_an if f.get("col_cytologies", 1) == 1 and un_an < age(30) else ans(d, 3)
        depistage("col", "Dépistage du cancer du col de l'utérus", 25, 65, suite_col, COL)

    for s in f.get("suivis", []):  # dentiste, vue, maladie : fréquence de la personne ou de son médecin
        if not s.get("tous_les_mois") or not s.get("dit_par"):
            r.demande(s["titre"], "À quelle fréquence, et qui l'a dit (vous, votre médecin) ?")
            continue
        base = jour(s["dernier"]) if s.get("dernier") else None
        r.pose(repere("sante", s["titre"]), s["titre"], plus_mois(base, s["tous_les_mois"]) if base else r.auj, s["dit_par"], rappel=30,
               glissante=not base)


def voiture(f, r):
    nom, circ = f["nom"], jour(f["mise_en_circulation"])
    controles = sorted(f.get("controles", []), key=lambda c: c["date"])
    cle, titre = repere("voiture", nom, "controle-technique"), f"Contrôle technique : {nom}"
    note = "Aucune convocation n'est envoyée."
    if not controles:
        quatre = ans(circ, 4)
        if quatre <= r.auj:
            r.demande("controle", "Date et résultat du dernier contrôle technique ?", CONTROLE)
        else:
            r.pose(cle, titre, quatre - JOUR, CONTROLE, plus_mois(quatre, -6), note, rappel=60)
    else:
        c = controles[-1]
        fait = jour(c["date"])
        if c["resultat"] not in ("favorable", "majeure", "critique"):
            raise ValueError("resultat : favorable, majeure ou critique")
        if c["resultat"] == "favorable" or c.get("contre_visite_favorable"):
            r.pose(cle, titre, ans(fait, 2) - JOUR, CONTROLE, note=note, rappel=60)
        else:
            limite = plus_mois(fait, 2) - JOUR
            if c["resultat"] == "critique":
                note = f"Défaillance critique : le contrôle n'était valable que le {fait:%d/%m/%Y}."
            r.pose(repere("voiture", nom, "contre-visite"), f"Contre-visite : {nom}", limite, CONTROLE, fait, note, rappel=30)

    if f.get("assurance_echeance"):
        r.pose(repere("voiture", nom, "assurance"), f"Assurance : {nom}", jour(f["assurance_echeance"]), "contrat", rappel=60)
    rev = f.get("revision") or {}
    if not rev.get("source") or not (rev.get("tous_les_mois") or rev.get("tous_les_km")):
        r.demande("revision", "Fréquence de révision dans le carnet d'entretien (mois, km, page) ?")
    elif not rev.get("derniere"):
        r.demande("revision", "Date (et kilométrage) de la dernière révision ?")
    else:
        dates = [(plus_mois(jour(rev["derniere"]), rev["tous_les_mois"]), "date")] if rev.get("tous_les_mois") else []
        km = sorted(((jour(x["date"]), x["km"]) for x in f.get("km", [])))
        if rev.get("tous_les_km"):
            if rev.get("derniere_km") is None or len(km) < 2 or km[-1][0] == km[0][0] or km[-1][1] <= km[0][1]:
                r.demande("km", "Kilométrage actuel ? Deux relevés espacés servent à estimer la révision.")
            else:
                par_jour = (km[-1][1] - km[0][1]) / (km[-1][0] - km[0][0]).days
                reste = rev["derniere_km"] + rev["tous_les_km"] - km[-1][1]
                if reste <= 0:  # seuil dépassé au dernier relevé
                    dates.append((km[-1][0], "kilométrage dépassé"))
                elif reste / par_jour <= 3650:  # au-delà de dix ans, l'estimation ne dit rien
                    dates.append((km[-1][0] + dt.timedelta(days=int(reste / par_jour)), "kilométrage estimé"))
        if dates:
            date, par = min(dates)
            r.pose(repere("voiture", nom, "revision"), f"Révision : {nom}", date, rev["source"], note=f"Première limite atteinte : {par}.", rappel=30)
    r.pose(repere("voiture", nom, "km"), f"Relever le kilométrage : {nom}", plus_mois(r.auj, 3), "suivi", rappel=0, tous_les=91, glissante=True)


def objet(f, r):
    nom = f["nom"]
    if f.get("achat") and f.get("garantie_mois"):
        fin = plus_mois(jour(f["achat"]), f["garantie_mois"]) - JOUR
        if fin >= r.auj:
            r.pose(repere("objet", nom, "garantie"), f"Fin de garantie : {nom}", fin, f.get("garantie_source") or "facture", rappel=30)
    else:
        r.demande("garantie", "Date d'achat et durée de garantie (facture) ?")
    if not f.get("entretiens"):
        r.demande("entretien", "Notice introuvable ou sans entretien : aucune fréquence posée.")
    for e in f.get("entretiens", []):
        if not (e.get("notice") and e.get("page") and e.get("tous_les_jours")):
            r.demande(e["titre"], "Fréquence sans page de notice : non posée.")
            continue
        base = jour(e.get("dernier") or f.get("achat") or str(r.auj))
        note = f"À racheter : {e['consommable']}" if e.get("consommable") else ""
        r.pose(repere("objet", nom, e["titre"]), f"{e['titre']} : {nom}", base + e["tous_les_jours"] * JOUR,
               f"{e['notice']}, page {e['page']}", note=note, rappel=min(7, e["tous_les_jours"] // 2), tous_les=e["tous_les_jours"],
               glissante=not (e.get("dernier") or f.get("achat")))


def ouvre(d, pas=1):
    """Le jour même ou le premier jour de semaine suivant (`pas=-1` : précédent). Les jours fériés ne sont pas lus."""
    while d.weekday() > 4:
        d += pas * JOUR
    return d


def freelance(f, r):
    """Micro-entreprise : une tâche par période, sur douze mois. Aucun montant, aucun identifiant, aucun envoi."""
    horizon = plus_mois(r.auj, 12)

    def pose(cle, periode, titre, date, source, note="", rappel=7, glissante=False):
        """Les 45 derniers jours restent visibles (`en_retard`). `glissante` : date indicative, une correction n'est pas écrasée."""
        if r.auj - 45 * JOUR <= date <= horizon:
            r.pose(repere("freelance", cle, periode), titre, date, source, note=note, rappel=rappel, glissante=glissante)

    def periodes(rythme):
        """(repère, libellé, dernier mois) : mois ou trimestres finis depuis peu ou à venir."""
        pas = 1 if rythme == "mensuelle" else 3
        debut = dt.date(r.auj.year - 1, 10, 1)
        for i in range(0, 30, pas):
            d = plus_mois(debut, i)
            fin = plus_mois(d, pas - 1)
            if pas == 1:
                yield f"{d:%Y-%m}", f"{MOIS[d.month - 1]} {d.year}", fin
            else:
                t = (d.month + 2) // 3
                yield f"{d.year}-t{t}", f"T{t} {d.year}", fin

    tva, ancien = f.get("tva"), f.get("reel_simplifie_2026")
    if ancien is None:
        r.demande("reel_simplifie_2026", "Étiez-vous au réel simplifié de TVA en 2026 (une CA12 reste alors à déposer, même en franchise en 2027) ?", FIN_RSI)
    elif ancien:
        pose("tva-ca12", "2026", "TVA : dernière déclaration annuelle (CA12 2026)", ouvre(ouvre(dt.date(2027, 5, 2)) + JOUR), CA3,
             "Deuxième jour ouvré après le 1er mai.", rappel=30)
    if not tva:
        r.demande("tva", "TVA : franchise, ou déclaration mensuelle ou trimestrielle ?", FIN_RSI)
    elif tva != "franchise":
        for cle, libelle, fin in periodes(tva):
            if ancien is not False and fin.year < 2027:
                continue  # 2026 : couvert par la CA12, ou réponse attendue
            pose("tva", cle, f"TVA : déclarer et payer {libelle} (CA3)", plus_mois(fin, 1).replace(day=15), CA3,
                 "La date exacte (entre le 15 et le 24) est affichée dans l'espace professionnel impots.gouv.fr.", glissante=True)

    if not f.get("urssaf"):
        r.demande("urssaf", "Déclaration Urssaf : tous les mois ou tous les trimestres ?", URSSAF)
    else:
        for cle, libelle, fin in periodes(f["urssaf"]):
            suivant = plus_mois(fin, 1)
            pose("urssaf", cle, f"Urssaf : déclarer le chiffre d'affaires {libelle}",
                 suivant.replace(day=calendar.monthrange(suivant.year, suivant.month)[1]), URSSAF)

    for an in (r.auj.year - 1, r.auj.year, r.auj.year + 1):
        if f.get("cfe_acompte"):
            pose("cfe-acompte", str(an), f"CFE {an} : acompte", ouvre(dt.date(an, 6, 15)), CFE,
                 "Seulement si la CFE de l'an passé dépasse 3 000 EUR.", rappel=14)
        pose("cfe", str(an), f"CFE {an} : payer", ouvre(dt.date(an, 12, 15)), CFE, "Avis dans l'espace professionnel impots.gouv.fr.", rappel=30)
        pose("revenus", str(an), f"Déclaration de revenus {an} : vérifier la date limite (2042-C-PRO)", dt.date(an, 4, 15), REVENUS,
             "Ce n'est pas la date limite : elle est publiée à l'ouverture de la déclaration.", glissante=True)
    pose("facture-electronique", "emission", "Facturation électronique : être prêt à émettre", dt.date(2027, 9, 1), EFACTURE,
         "La réception est obligatoire depuis le 01/09/2026 : la vérifier aussi dans l'outil de facturation.", rappel=60)

    if "cra" not in f:
        r.demande("cra", "Sur quels portails saisir un CRA chaque mois ? Liste vide si aucun.")
    for cle, libelle, fin in periodes("mensuelle"):
        dernier = fin.replace(day=calendar.monthrange(fin.year, fin.month)[1])
        portails = ", ".join(f.get("cra", []))
        de = "d'" if libelle[0] in "ao" else "de "
        pose("cra-facture", cle, f"{'CRA et facture' if portails else 'Facture'} {de}{libelle}", ouvre(dernier, -1), "règle de la personne",
             (f"CRA : {portails}. " if portails else "") + "Brouillon de facture dans l'outil, relu et validé à la main.", rappel=0)


def calculer(genre, fiche, aujourdhui):
    r = Registre(aujourdhui)
    {"sante": sante, "voiture": voiture, "objet": objet, "freelance": freelance}[genre](fiche, r)
    return r.rendu()


if __name__ == "__main__":
    p = argparse.ArgumentParser(description="Échéances de la vie courante")
    p.add_argument("genre", choices=["sante", "voiture", "objet", "freelance"])
    p.add_argument("--jour", type=jour, default=dt.date.today())
    o = p.parse_args()
    json.dump(calculer(o.genre, json.load(sys.stdin), o.jour), sys.stdout, ensure_ascii=False, indent=1)
    print()
