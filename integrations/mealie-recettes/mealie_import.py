#!/usr/bin/env python3
"""Crée dans Mealie des recettes lues dans des fichiers JSON (schema.org Recipe étendu, voir SCHEMA.md).

Lit, valide et convertit les recettes. Ne supprime rien, ne lit aucune adresse.
Corps limité à la liste fermée de la route « cuisine ». Exécution : mealie_mcp_import.py.

Modes :
  --dry-run                 liste le plan, aucun accès réseau
  --emit-calls              écrit les appels createRecipe/updateRecipe en JSONL (pour un agent muni du connecteur « Ma cuisine »)
"""
import argparse
import glob
import json
import re
import sys
import unicodedata


def slugify(name):
    s = unicodedata.normalize("NFKD", name.replace("œ", "oe").replace("Œ", "OE").replace("æ", "ae")).encode("ascii", "ignore").decode().lower()
    return re.sub(r"-+", "-", re.sub(r"[^a-z0-9]+", "-", s)).strip("-")


def iso_to_text(d):
    m = re.fullmatch(r"PT(?:(\d+)H)?(?:(\d+)M)?", d or "")
    if not m or not (m.group(1) or m.group(2)):
        return d or ""
    h, mi = m.group(1), m.group(2)
    return " ".join(x for x in [f"{h} h" if h else "", f"{mi} min" if mi else ""] if x)


def chunks(text, limit):
    """Coupe un texte en morceaux de `limit` caractères au plus, à une fin de phrase ou de segment."""
    out = []
    while len(text) > limit:
        cut = max(text.rfind(sep, 0, limit) for sep in (". ", " ; ", " : ", ", ", " "))
        cut = cut if cut > limit // 2 else limit
        out.append(text[:cut + 1].strip())
        text = text[cut + 1:].strip()
    return out + [text] if text else out


def build_patch(r):
    """Corps accepté par la liste fermée de la passerelle (updateRecipe) : name, description (2000),
    recipeYield (100), recipeIngredient[{note<=300}] et recipeInstructions[{text<=2000}], 100 éléments au plus.
    Temps, étiquettes, appareils et conservation sont donc écrits en clair dans la description et en dernière étape."""
    x = r.get("x_cuisine", {})
    kw = r.get("keywords", [])
    if isinstance(kw, str):
        kw = [k.strip() for k in kw.split(",") if k.strip()]
    times = " · ".join(f"{lab} {iso_to_text(r.get(k))}" for lab, k in
                       (("Préparation", "prepTime"), ("Cuisson", "cookTime"), ("Total", "totalTime")) if r.get(k))
    prot = r.get("nutrition", {}).get("proteinContent")
    head = [r.get("description", ""), times, f"Protéines : {prot} par portion (estimation)" if prot else "",
            "Étiquettes : " + ", ".join(kw) if kw else ""]
    desc = "\n".join(h for h in head if h)
    while len(desc) > 1600:
        desc = desc[:desc.rfind(" ", 0, 1590)] + "…"
    ingredients = [{"note": c} for i in r.get("recipeIngredient", []) for c in chunks(i, 240)]
    steps = []
    for s in r.get("recipeInstructions", []):
        t = (s.get("name", "") + " — " if isinstance(s, dict) and s.get("name") else "") + (s["text"] if isinstance(s, dict) else s)
        steps += [{"text": c} for c in chunks(t, 1600)]
    for title, key in (("Appareils", "appareil"), ("Conservation", "conservation"),
                       ("Réchauffage", "rechauffage"), ("Notes", "notes")):
        v = x.get(key)
        if v:
            steps += [{"text": c} for c in chunks(f"{title} : " + (", ".join(v) if isinstance(v, list) else str(v)), 1600)]
    p = {"name": r["name"], "description": desc, "recipeYield": r.get("recipeYield", "")[:100],
         "recipeIngredient": ingredients[:100], "recipeInstructions": steps[:100]}
    if len(ingredients) > 100 or len(steps) > 100:
        raise SystemExit(f"trop d'éléments : {r['name']}")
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


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("files", nargs="+")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--emit-calls", action="store_true")
    a = ap.parse_args(argv)
    recipes = load(a.files)
    if a.emit_calls:
        for r in recipes:
            patch, _ = build_patch(r)
            print(json.dumps({"tool": "createRecipe", "args": {"body": {"name": r["name"]}}}, ensure_ascii=False))
            print(json.dumps({"tool": "updateRecipe", "args": {"path": {"slug": slugify(r["name"])}, "body": patch}},
                             ensure_ascii=False))
        return 0
    if True:
        for r in recipes:
            print(f"{slugify(r['name'])}\t{len(r.get('recipeIngredient', []))} ingrédients\t"
                  f"{len(r.get('recipeInstructions', []))} étapes")
        print(f"{len(recipes)} recettes (aucun accès réseau)")
        return 0


if __name__ == "__main__":
    sys.exit(main())
