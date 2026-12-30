#!/usr/bin/env python3
"""Regenerate the static Stremio catalogs of anime by demographic (PLT-1164).

Kitsu files anime under shounen, shoujo, seinen and josei, but its Stremio addon
offers no such filter. This reads Kitsu's public API (no key) and writes one
whole catalog per demographic and type. Run by hand to refresh:
    python3 scripts/kitsu-types-catalogs.py
"""
import http.client
import json
import pathlib
import urllib.parse

OUT = pathlib.Path(__file__).resolve().parent.parent / "k8s/applications/media/polyfin/kitsu-types/data"
TYPES = {"shonen": "shounen", "shojo": "shoujo", "seinen": "seinen", "josei": "josei"}


def get(url):
    """Read one page of the Kitsu API. Only kitsu.io is ever contacted, whatever the next link says."""
    parts = urllib.parse.urlsplit(url)
    headers = {"Accept": "application/vnd.api+json", "User-Agent": "catalog-generator"}
    for attempt in range(5):
        # Audit rule about Python before 3.4.3: certificates are verified here, and the host is fixed.
        connection = http.client.HTTPSConnection("kitsu.io", timeout=60)  # nosemgrep: httpsconnection-detected
        try:
            connection.request("GET", f"{parts.path}?{parts.query}", headers=headers)
            response = connection.getresponse()
            body = response.read()
            if response.status == 200:
                return json.loads(body)
            if attempt == 4:
                raise RuntimeError(f"Kitsu answered {response.status}")
        except OSError:
            if attempt == 4:
                raise
        finally:
            connection.close()


def meta(item):
    a = item["attributes"]
    movie = a.get("subtype") == "movie"
    out = {"id": f"kitsu:{item['id']}", "type": "movie" if movie else "series", "name": a["canonicalTitle"]}
    poster = (a.get("posterImage") or {}).get("small")
    if poster:
        out["poster"] = poster.split("?")[0]
    if a.get("startDate"):
        out["releaseInfo"] = a["startDate"][:4]
    if a.get("averageRating"):
        out["imdbRating"] = f"{float(a['averageRating']) / 10:.1f}"
    return out


def read(category):
    query = urllib.parse.urlencode({
        "filter[categories]": category,
        "sort": "-userCount",
        "page[limit]": 20,
        "fields[anime]": "canonicalTitle,subtype,posterImage,startDate,averageRating",
    })
    url, found = f"https://kitsu.io/api/edge/anime?{query}", {}
    while url:
        page = get(url)
        for item in page["data"]:
            if item["attributes"].get("subtype") != "music":
                found[item["id"]] = meta(item)
        url = page.get("links", {}).get("next")
    return list(found.values())


def write(name, value):
    (OUT / name).write_text(json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf-8")


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    catalogs = []
    for name, category in TYPES.items():
        metas = read(category)
        for kind in ("series", "movie"):
            kept = [m for m in metas if m["type"] == kind]
            write(f"{kind}-{name}.json", {"metas": kept})
            catalogs.append({"type": kind, "id": name, "name": name.capitalize()})
            print(f"{name} {kind}: {len(kept)}")
    write("manifest.json", {
        "id": "dev.smadja.kitsu-types",
        "version": "1.0.0",
        "name": "Kitsu par type",
        "description": "Anime by demographic, from Kitsu",
        "resources": ["catalog"],
        "types": ["series", "movie"],
        "catalogs": catalogs,
    })


if __name__ == "__main__":
    main()
