#!/usr/bin/env python3
"""Crée dans Mealie des recettes lues dans des fichiers JSON (schema.org Recipe étendu, voir SCHEMA.md).

Idempotent : une recette dont le slug existe déjà est ignorée. Ne supprime jamais rien. Ne lit aucune adresse.
Mêmes appels que la route « cuisine » de la passerelle : GET /recipes/{slug}, POST /recipes (nom seul), PATCH /recipes/{slug}.

Modes :
  --dry-run                 liste le plan, aucun accès réseau
  --emit-calls              écrit les appels createRecipe/updateRecipe en JSONL (pour un agent muni du connecteur « Ma cuisine »)
  --base-url U              exécute contre Mealie ; le jeton vient de la variable MEALIE_TOKEN (jamais affiché)
"""
import argparse
import glob
import json
import os
import re
import sys
import unicodedata
import urllib.error
import urllib.request


def slugify(name):
    s = unicodedata.normalize("NFKD", name).encode("ascii", "ignore").decode().lower()
    return re.sub(r"-+", "-", re.sub(r"[^a-z0-9]+", "-", s)).strip("-")


def iso_to_text(d):
    m = re.fullmatch(r"PT(?:(\d+)H)?(?:(\d+)M)?", d or "")
    if not m or not (m.group(1) or m.group(2)):
        return d or ""
    h, mi = m.group(1), m.group(2)
    return " ".join(x for x in [f"{h} h" if h else "", f"{mi} min" if mi else ""] if x)


def build_patch(r):
    x = r.get("x_cuisine", {})
    kw = r.get("keywords", [])
    if isinstance(kw, str):
        kw = [k.strip() for k in kw.split(",") if k.strip()]
    desc = r.get("description", "")
    if kw:
        desc = (desc + "\n\n" if desc else "") + "Étiquettes : " + ", ".join(kw)
    notes = []
    for title, key in (("Appareils", "appareil"), ("Conservation", "conservation"),
                       ("Réchauffage", "rechauffage"), ("Notes", "notes")):
        v = x.get(key)
        if v:
            notes.append({"title": title, "text": ", ".join(v) if isinstance(v, list) else str(v)})
    steps = []
    for s in r.get("recipeInstructions", []):
        steps.append({"title": s.get("name", ""), "text": s["text"]} if isinstance(s, dict) else {"title": "", "text": s})
    nut = {k: re.sub(r"[^\d.,]", "", str(v)) or str(v) for k, v in r.get("nutrition", {}).items()
           if k in ("calories", "proteinContent", "carbohydrateContent", "fatContent", "fiberContent")}
    p = {
        "name": r["name"], "description": desc,
        "recipeYield": r.get("recipeYield", ""),
        "prepTime": iso_to_text(r.get("prepTime")), "performTime": iso_to_text(r.get("cookTime")),
        "totalTime": iso_to_text(r.get("totalTime")),
        "recipeIngredient": [{"note": i, "title": None} for i in r.get("recipeIngredient", [])],
        "recipeInstructions": steps, "notes": notes, "nutrition": nut,
    }
    return p, kw


def load(paths):
    out, seen = [], set()
    for f in sorted(p for pat in paths for p in glob.glob(pat)):
        for r in json.load(open(f, encoding="utf-8")):
            s = slugify(r["name"])
            if s in seen:
                raise SystemExit(f"doublon dans les fichiers : {r['name']}")
            seen.add(s)
            out.append(r)
    return out


class Mealie:
    def __init__(self, base, token):
        self.base, self.token = base.rstrip("/"), token

    def call(self, method, path, body=None):
        req = urllib.request.Request(
            self.base + path, method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": "Bearer " + self.token, "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                return resp.status, json.loads(resp.read() or b"null")
        except urllib.error.HTTPError as e:
            return e.code, None


def run(recipes, api, with_tags=False):
    stats = {"créées": 0, "ignorées": 0, "échecs": []}
    for r in recipes:
        slug = slugify(r["name"])
        st, _ = api.call("GET", f"/api/recipes/{slug}")
        if st == 200:
            stats["ignorées"] += 1
            continue
        st, created = api.call("POST", "/api/recipes", {"name": r["name"]})
        if st not in (200, 201):
            stats["échecs"].append((r["name"], f"POST {st}"))
            continue
        slug = created if isinstance(created, str) else (created or {}).get("slug", slug)
        patch, kw = build_patch(r)
        if with_tags:
            patch["tags"] = [{"name": k, "slug": slugify(k)} for k in kw]
        st, _ = api.call("PATCH", f"/api/recipes/{slug}", patch)
        if st != 200:
            stats["échecs"].append((r["name"], f"PATCH {st}"))
        else:
            stats["créées"] += 1
    return stats


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("files", nargs="+")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--emit-calls", action="store_true")
    ap.add_argument("--base-url")
    ap.add_argument("--with-tags", action="store_true")
    a = ap.parse_args(argv)
    recipes = load(a.files)
    if a.emit_calls:
        for r in recipes:
            patch, _ = build_patch(r)
            print(json.dumps({"tool": "createRecipe", "args": {"name": r["name"]}}, ensure_ascii=False))
            print(json.dumps({"tool": "updateRecipe", "args": {"slug": slugify(r["name"]), "body": patch}},
                             ensure_ascii=False))
        return 0
    if a.dry_run or not a.base_url:
        for r in recipes:
            print(f"{slugify(r['name'])}\t{len(r.get('recipeIngredient', []))} ingrédients\t"
                  f"{len(r.get('recipeInstructions', []))} étapes")
        print(f"{len(recipes)} recettes (aucun accès réseau)")
        return 0
    tok = os.environ.get("MEALIE_TOKEN")
    if not tok:
        sys.exit("MEALIE_TOKEN absent")
    s = run(recipes, Mealie(a.base_url, tok), a.with_tags)
    print(json.dumps(s, ensure_ascii=False))
    return 1 if s["échecs"] else 0


if __name__ == "__main__":
    sys.exit(main())
