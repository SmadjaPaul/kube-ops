#!/usr/bin/env bash
# Contrat hors réseau de la release Pi versionnée, lue par le travail planifié d'Optio. La politique
# d'admission est le geste réservé de Paul ; pas de canari artificiel par image (PLT-671).
#   * image et bundles épinglés par digest, image identique à celle de la politique pi-image.yaml ;
#   * chaque dépôt admis existe dans l'export Atlas et son profil dispose d'un bundle verrouillé ;
#   * aucune preuve de canari n'est exigée par dépôt ;
#   * aucune clé ni valeur qui ressemble à un secret.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
release="$ROOT/scripts/optio/pi-release.json"
policy="$ROOT/k8s/infrastructure/security/optio-agents/pi-image.yaml"
fail() { echo "OPTIO_PI_RELEASE=FAIL $*" >&2; exit 1; }

jq -e '
  def pin: type == "string" and test("^[a-z0-9][a-z0-9._:/-]+@sha256:[a-f0-9]{64}$");
  . as $r
  | (.owner == "SmadjaPaul")
  and (.pi.image | pin)
  and (.pi.bundles | type == "object" and length > 0 and all(.[]; pin))
  and (.pi.admit | type == "array")
  and all(.pi.admit[]; . as $n
    | ([$r.repos[] | select(.name == $n)] | length == 1)
    and ($r.pi.bundles[[$r.repos[] | select(.name == $n)][0].factory_profile] | pin))
  and ((.pi | has("evidence")) | not)
' "$release" >/dev/null || fail "forme, épinglages ou canari artificiel requis"

image="$(jq -r '.pi.image' "$release")"
grep -qF "value: \"$image\"" "$policy" || fail "image différente de la politique pi-image.yaml"

if grep -qiE '"[^"]*(token|secret|password|api_?key|credential)[^"]*"[[:space:]]*:' "$release"; then
  fail "clé de type secret dans la release"
fi

echo "OPTIO_PI_RELEASE=PASS"
