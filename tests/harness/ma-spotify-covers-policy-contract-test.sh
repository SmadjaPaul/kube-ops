#!/usr/bin/env bash
# PRD-101 : contrat statique de la politique Cilium de Music Assistant sur les deux
# constats reseau hors perimetre releves le 24/11/2026 (Hubble).
#
#   1. 249 rejets POLICY_DENIED de MA vers i.scdn.co (pochettes Spotify) : la sortie
#      doit admettre l'hote sur HTTPS, par une regle toFQDNs dont le motif franchit
#      les points (`**`) : en Cilium, `*` ne franchit pas un point (kube-ops#1986).
#   2. SYN de MA vers 10.0.35.241:8443 sans reponse (Android TV du salon, PLT-413) :
#      le port est deja admis par la regle de controle Cast (PRD-125) ; un SYN sans
#      reponse n'est pas un refus Cilium. Aucune elargissement de la politique n'est
#      admissible : cause NOT_PROVEN, classement documente.
#
# Le refus est statique : le runbook doit porter le classement des deux constats.
# Le test est statique : mktemp, aucune ecriture dans le depot, aucun port fixe,
# aucun acces cluster.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app_dir="$repo_root/k8s/applications/automation/music-assistant"
policy="$app_dir/networkpolicy.yaml"
runbook="$repo_root/docs/runbooks/music-assistant-polyfin.md"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/ma-spotify-covers.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "MA_SPOTIFY_COVERS_POLICY_TEST=FAIL $*" >&2
  exit 1
}

[ -f "$policy" ] || fail "politique absente: k8s/applications/automation/music-assistant/networkpolicy.yaml"
[ -f "$runbook" ] || fail "runbook absent: docs/runbooks/music-assistant-polyfin.md"

yq -o=json -I=0 '.spec.egress' "$policy" >"$tmp/egress.json"

python3 -I - "$tmp/egress.json" "$runbook" <<'PY' || fail "contrat statique de la politique MA non satisfait"
import ipaddress
import json
import re
import sys

egress = json.load(open(sys.argv[1]))
runbook = open(sys.argv[2], encoding="utf-8").read()

SPOTIFY_HOST = "i.scdn.co"
MEDIA_CIDR = "10.0.35.0/24"
CAST_PORTS = {"8008", "8009", "8443"}
# Domaines admis en sortie par FQDN (inventaire) : pochettes et metadonnees d'artistes,
# CDN Spotify, CDN TorBox. Hors de cet ensemble, la regle est refusee.
ALLOWED_SUFFIXES = {
    "scdn.co",
    "musicbrainz.org",
    "coverartarchive.org",
    "fanart.tv",
    "theaudiodb.com",
    "tb-cdn.st",
}


def pattern_regex(pattern):
    """Motif Cilium vers regex : `*` ne franchit pas un point, `**` le franchit."""
    out = []
    i = 0
    while i < len(pattern):
        if pattern[i:i + 2] == "**":
            out.append(r".+")
            i += 2
        elif pattern[i] == "*":
            out.append(r"[^.]+")
            i += 1
        else:
            out.append(re.escape(pattern[i]))
            i += 1
    return re.compile("^" + "".join(out) + "$", re.IGNORECASE)


def suffix_of(pattern):
    """Domaine de dernier niveau d'un motif ou d'un nom exact (sans les jokers)."""
    cleaned = re.sub(r"\*+", "", pattern).lstrip(".")
    labels = [label for label in cleaned.split(".") if label]
    if len(labels) < 2:
        return ""
    return ".".join(labels[-2:])


def fqdn_entries():
    """(motif, regex, ports TCP admis) pour chaque entree toFQDNs de la sortie."""
    entries = []
    for rule in egress:
        ports = set()
        for to_ports in rule.get("toPorts") or []:
            for port in to_ports.get("ports") or []:
                if port.get("protocol", "TCP") == "TCP":
                    ports.add(str(port.get("port")))
        for entry in rule.get("toFQDNs") or []:
            if "matchName" in entry:
                name = entry["matchName"]
                entries.append((name, re.compile("^" + re.escape(name) + "$", re.IGNORECASE), ports))
            elif "matchPattern" in entry:
                pattern = entry["matchPattern"]
                entries.append((pattern, pattern_regex(pattern), ports))
            else:
                sys.exit(f"toFQDNs sans matchName ni matchPattern : {entry}")
    return entries


entries = fqdn_entries()

# --- 1. Constat i.scdn.co : les pochettes Spotify doivent etre admises sur HTTPS ----
matching = [(motif, ports) for motif, regex, ports in entries if regex.match(SPOTIFY_HOST)]

if not matching:
    sys.exit(f"aucune regle toFQDNs n'admet {SPOTIFY_HOST} : pochettes Spotify refusees (POLICY_DENIED)")
for motif, ports in matching:
    if ports != {"443"}:
        sys.exit(f"{motif} admet {sorted(ports)} : attendu HTTPS seul (443/TCP)")
# Le motif qui admet l'hote doit franchir les points : `*.scdn.co` couvre i.scdn.co mais
# pas un libelle en profondeur du CDN (kube-ops#1986) : la regle doit utiliser `**`.
for motif, _ in matching:
    if motif.startswith("*") and not motif.startswith("**"):
        sys.exit(f"motif {motif} : `*` ne franchit pas un point (kube-ops#1986), utiliser `**`")

# --- 2. Domaine des FQDNs admis : ni liste ouverte ni joker global ----------------
for motif, _regex, _ports in entries:
    suffix = suffix_of(motif)
    if suffix not in ALLOWED_SUFFIXES:
        sys.exit(f"FQDN {motif} : domaine {suffix or '(vide)'} hors de l'inventaire {sorted(ALLOWED_SUFFIXES)}")

# --- 3. Chaque regle de sortie limite ses ports ------------------------------------
for rule in egress:
    to_ports = rule.get("toPorts") or []
    if not to_ports:
        sys.exit("regle de sortie sans restriction de port (acces large)")
    for ports in to_ports:
        for port in ports.get("ports") or []:
            if str(port.get("port")) == "*":
                sys.exit("regle de sortie avec port joker '*' (acces large)")

# --- 4. Constat 10.0.35.241:8443 : deja admis, aucun elargissement ---------------
media_rules = [rule for rule in egress if "toCIDR" in rule
               and any(ipaddress.ip_network(cidr) == ipaddress.ip_network(MEDIA_CIDR) for cidr in rule["toCIDR"])]
if not media_rules:
    sys.exit(f"aucune regle de sortie vers {MEDIA_CIDR} : le VLAN Media n'est plus admis")
admitted = set()
for rule in media_rules:
    for to_ports in rule.get("toPorts") or []:
        for port in to_ports.get("ports") or []:
            admitted.add(str(port.get("port")))
missing = CAST_PORTS - admitted
if missing:
    sys.exit(f"ports de controle Cast non admis vers {MEDIA_CIDR} : {sorted(missing)}")
if not admitted <= CAST_PORTS | {"1400", "1443"}:
    sys.exit(f"ports admis vers {MEDIA_CIDR} hors controle Cast : {sorted(admitted - CAST_PORTS - {'1400', '1443'})}")

# --- 5. Le classement des deux constats est ecrit (raison ecrite) ------------------
for needle in ("PRD-101", SPOTIFY_HOST, "10.0.35.241", "8443", "NOT_PROVEN"):
    if needle not in runbook:
        sys.exit(f"le runbook ne classe pas le constat ({needle} absent)")

print(f"policy : {SPOTIFY_HOST} admis sur 443, {len(entries)} entree(s) FQDN dans l'inventaire ; "
      f"ports Cast {sorted(CAST_PORTS)} admis vers {MEDIA_CIDR}")
PY

echo "MA_SPOTIFY_COVERS_POLICY_TEST=PASS pochettes Spotify admises en HTTPS ; ports Cast inchanges vers le VLAN Media ; classement PRD-101 present"
