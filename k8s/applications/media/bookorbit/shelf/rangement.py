#!/usr/bin/env python3
"""Rangement des nouveaux livres BookOrbit dans les rayons (PRD-124, D-2027-01-01-02).

Lit les livres sans étiquette de rayon (« À ranger »), choisit un rayon d'après le genre importé et le titre,
puis pose l'étiquette `rayon-*` via bulk-update-tags. Sans modèle de langue : règles fixes, ordre de priorité.
Par défaut en simulation (DRY_RUN=true) : rien n'est écrit, la décision de chaque livre est affichée.
Stdlib seulement. Ne supprime rien, ne déplace aucun fichier, ne touche qu'aux étiquettes rayon-*.
"""
import http.client
import json
import os
import re
import sys

# Hôte fixe du service interne (namespace media) : pas d'URL dynamique.
HOST = "bookorbit.media.svc.cluster.local"
PREFIX = "/api/v1"
KEY = os.environ.get("BOOKORBIT_API_KEY", "")
DRY_RUN = os.environ.get("DRY_RUN", "true").lower() != "false"
PAGE = 100
TIMEOUT = 20

# Ordre de priorité : le premier rayon dont une règle correspond l'emporte. Genres en minuscules.
# Les règles de titre sont prioritaires sur le genre (ex. une BD au genre « Fiction » reste une BD).
SHELVES = [
    ("rayon-bd", "Bandes dessinées", {"title": [r"\btome\b.*\b(bd|comics?)\b"], "genre": ["comic"]}, []),
    ("rayon-mangas", "Mangas", {"title": [r"\bmanga\b"], "genre": ["manga"]}, ["light novel"]),
    ("rayon-sf-fantasy", "Science-fiction et fantasy",
     {"genre": ["science fiction", "science-fiction", "sci-fi", "fantasy", "space opera", "speculative fiction", "sf"]}, []),
    ("rayon-informatique", "Informatique",
     {"genre": ["technology", "computers", "programming"], "title": [r"\bpython\b", r"\bgo programming\b", r"\bsecurity\+", r"\bcloud\b"]}, []),
    ("rayon-cuisine", "Cuisine et nutrition",
     {"genre": ["cooking", "cookbooks", "food", "diet", "nutrition", "fitness"]}, []),
    ("rayon-economie", "Économie et gestion",
     {"genre": ["business", "economics", "entrepreneurship", "finance", "money", "careers", "leadership", "management"]}, []),
    ("rayon-dev-perso", "Développement personnel",
     {"genre": ["self help", "self-help", "self-improvement", "personal development", "personal growth", "productivity",
                "psychology", "spirituality", "inspirational", "taoism", "mental health"]}, []),
    ("rayon-education", "Éducation et culture générale",
     {"genre": ["school", "read for school", "high school", "reference"]}, []),
    ("rayon-essais", "Essais, histoire et société",
     {"genre": ["essai", "politics", "history", "biography", "memoir", "political science", "philosophy"]}, []),
    ("rayon-romans", "Romans et classiques",
     {"genre": ["fiction", "literary fiction", "novels", "classics", "literature", "roman", "romance"]}, []),
]
TAGS = [tag for tag, _, _, _ in SHELVES]


def _req(method, path, body=None):
    conn = http.client.HTTPConnection(HOST, 80, timeout=TIMEOUT)
    headers = {"Authorization": "Bearer " + KEY}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    try:
        conn.request(method, PREFIX + path, body=data, headers=headers)
        resp = conn.getresponse()
        raw = resp.read()
    finally:
        conn.close()
    if resp.status >= 400:
        raise RuntimeError(f"BookOrbit {method} {path} : HTTP {resp.status}")
    return json.loads(raw) if raw else None


def choose_shelf(title, genres):
    """Retourne l'étiquette du rayon, ou None si aucune règle ne correspond (reste dans « À ranger »)."""
    title_l = (title or "").lower()
    genres_l = [g.lower() for g in genres or []]
    for tag, _, rules, excluded in SHELVES:
        if any(any(ex in g for ex in excluded) for g in genres_l):
            continue
        for pattern in rules.get("title", []):
            if re.search(pattern, title_l):
                return tag
        for needle in rules.get("genre", []):
            # Un mot court (« sf ») doit être le genre entier, pas une partie d'un autre mot.
            if any(g == needle or (len(needle) > 3 and needle in g) for g in genres_l):
                return tag
    return None


def unlabelled_filter():
    return {"type": "group", "join": "AND", "rules": [
        {"type": "rule", "field": "tag", "operator": "excludesAll", "value": TAGS}]}


def iter_unlabelled():
    page = 1
    while True:
        body = {"filter": unlabelled_filter(), "sort": [{"field": "title", "dir": "asc"}],
                "pagination": {"page": page, "size": PAGE}}
        res = _req("POST", "/books/query", body)
        items = res.get("items", []) if isinstance(res, dict) else []
        for item in items:
            yield item
        if len(items) < PAGE:
            return
        page += 1


def main():
    if not KEY:
        print("RANGEMENT=FAIL reason=cle_absente", file=sys.stderr)
        return 1
    plan = {}
    left = 0
    for book in iter_unlabelled():
        bid = book.get("id")
        title = book.get("title") or ""
        genres = book.get("genres") or []
        tag = choose_shelf(title, genres)
        print(json.dumps({"bookId": bid, "title": title, "shelf": tag}, ensure_ascii=False))
        if tag is None:
            left += 1
        else:
            plan.setdefault(tag, []).append(bid)
    print(f"RANGEMENT_PLAN dry_run={DRY_RUN} rayons={ {t: len(ids) for t, ids in plan.items()} } reste_a_ranger={left}")
    if DRY_RUN:
        print("RANGEMENT=PASS mode=simulation (aucune écriture)")
        return 0
    for tag, ids in plan.items():
        for start in range(0, len(ids), PAGE):
            _req("POST", "/books/bulk-update-tags",
                 {"bookIds": ids[start:start + PAGE], "mode": "add", "tags": [tag]})
    print("RANGEMENT=PASS mode=ecriture")
    return 0


if __name__ == "__main__":
    sys.exit(main())
