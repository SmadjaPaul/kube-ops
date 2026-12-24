#!/usr/bin/env bash
# Contrat hors réseau de la release Pi versionnée, lue par le travail planifié d'Optio. La politique
# d'admission est le geste réservé de Paul ; pas de canari artificiel par image (PLT-671).
#   * image et bundles épinglés par digest, image identique à celle de la politique pi-image.yaml ;
#   * chaque dépôt admis existe dans l'export Atlas et son profil dispose d'un bundle verrouillé ;
#   * chaque dépôt admis reçoit l'image Pi (politique pi-image.yaml) ;
#   * l'observation runtime est optionnelle et ne conditionne jamais l'admission ;
#   * `pi.evidence` peut enregistrer une tâche réelle observée après son exécution ;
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
  and (.ordinary_creators | type == "array" and length > 0
    and all(.[]; type == "string" and test("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")))
  and (.pi.image | pin)
  and (.pi.bundles | type == "object" and length > 0 and all(.[]; pin))
  and (.pi.admit | type == "array")
  and ((.pi.evidence // {}) | type == "object")
  and all(.pi.admit[]; . as $n
    | ([$r.repos[] | select(.name == $n)] | length == 1)
    and ($r.pi.bundles[[$r.repos[] | select(.name == $n)][0].factory_profile] | pin))
' "$release" >/dev/null || fail "forme de release, admission ou épinglages invalides"

# `pi.optio` est la seule version qu'une preuve peut citer : elle suit le chart Optio déployé.
chart="$(awk '$1 == "-" { optio = ($2 == "name:" && $3 == "optio") } optio && $1 == "version:" { print $2 }' \
  "$ROOT/k8s/applications/platform/optio/kustomization.yaml")"
[[ "$chart" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version du chart Optio illisible"
[ "$(jq -r '.pi.optio' "$release")" = "$chart" ] ||
  fail "pi.optio diffère du chart Optio $chart : mettre à jour scripts/optio/pi-release.json"

jq -en --arg image "$(jq -r '.pi.image' "$release")" '
  {pi: {evidence: {"agent-harness": {
    optio: "0.26.12", image: $image, task: "00000000-0000-4000-8000-000000000001"}}}}
  | (.pi.evidence | type == "object" and .["agent-harness"].optio == "0.26.12"
     and .["agent-harness"].image == $image and (.["agent-harness"].task | type == "string"))
' >/dev/null || fail "registre optionnel de preuve runtime"

# PLT-686 : le dépôt website est admis sur Pi avec son profil web, son bundle verrouillé et
# son merge humain inchangé (`pr-only` : aucune tâche ni aucun script ne merge ses PR).
jq -e '
  def pin: type == "string" and test("^[a-z0-9][a-z0-9._:/-]+@sha256:[a-f0-9]{64}$");
  . as $r
  | [$r.repos[] | select(.name == "website")] as $w
  | ($w | length) == 1
  and ($w[0].factory_profile == "web")
  and ($w[0].factory_merge == "pr-only")
  and ($r.pi.admit | index("website") != null)
  and ($r.pi.bundles[$w[0].factory_profile] | pin)
' "$release" >/dev/null || fail "website n'est pas admis sur Pi (profil web, bundle verrouillé, merge humain)"

# Chaque dépôt admis sur Pi doit recevoir l'image Pi : sans elle, le pod garderait l'image
# par défaut et le profil ne serait jamais résolu. Le libellé est l'URL du dépôt en minuscules,
# les caractères autres que alphanumériques, point et tiret remplacés par `_` (Optio).
owner="$(jq -r '.owner' "$release" | tr '[:upper:]' '[:lower:]')"
while IFS= read -r repo; do
  [ -n "$repo" ] || continue
  label="https___github.com_${owner}_$(tr '[:upper:]' '[:lower:]' <<<"$repo")"
  grep -qxF "            - $label" "$policy" ||
    fail "dépôt admis sans l'image Pi ($repo) : $label absent de pi-image.yaml"
done < <(jq -r '.pi.admit[]' "$release")

image="$(jq -r '.pi.image' "$release")"
grep -qF "value: \"$image\"" "$policy" || fail "image différente de la politique pi-image.yaml"

if grep -qiE '"[^"]*(token|secret|password|api_?key|credential)[^"]*"[[:space:]]*:' "$release"; then
  fail "clé de type secret dans la release"
fi

echo "OPTIO_PI_RELEASE=PASS"
