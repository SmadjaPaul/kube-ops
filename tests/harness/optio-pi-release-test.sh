#!/usr/bin/env bash
# PLT-542 : contrat hors réseau de la release Pi versionnée (scripts/optio/pi-release.json), lue par le
# travail planifié d'Optio (`dispatch.sh --pi-release`). Le dispatcher la revalide et relit chaque preuve
# auprès d'Optio avant toute écriture ; ce test garde la forme et l'absence de secret au merge.
#   * image et bundles épinglés par digest, image identique à celle de la politique pi-image.yaml ;
#   * chaque dépôt admis existe dans l'export Atlas et a sa propre preuve (même image, UUID) ;
#   * aucune clé ni valeur qui ressemble à un secret.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
release="$ROOT/scripts/optio/pi-release.json"
policy="$ROOT/k8s/infrastructure/security/optio-agents/pi-image.yaml"
fail() { echo "OPTIO_PI_RELEASE=FAIL $*" >&2; exit 1; }

jq -e '
  def pin: type == "string" and test("^[a-z0-9][a-z0-9._:/-]+@sha256:[a-f0-9]{64}$");
  def uuid: type == "string" and test("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$");
  . as $r
  | (.owner == "SmadjaPaul")
  and (.pi.image | pin)
  and (.pi.bundles | type == "object" and length > 0 and all(.[]; pin))
  and (.pi.admit | type == "array")
  and all(.pi.admit[]; . as $n
    | ([$r.repos[] | select(.name == $n)] | length == 1)
    and ($r.pi.bundles[[$r.repos[] | select(.name == $n)][0].factory_profile] | pin)
    and ($r.pi.evidence[$n] | type == "object" and .optio == "0.26.4"
      and .image == $r.pi.image and (.task | uuid)))
' "$release" >/dev/null || fail "forme, épinglages ou preuve par dépôt admis"

image="$(jq -r '.pi.image' "$release")"
grep -qF "value: \"$image\"" "$policy" || fail "image différente de la politique pi-image.yaml"

# Retour arrière atomique : toute image factory-optio-pi épinglée dans la politique, le CronJob et l'admission
# des Jobs de revue est celle de la release, sinon un revert partiel laisserait des digests mélangés.
for f in "$ROOT/k8s/infrastructure/security/optio-agents/pi-image.yaml" \
  "$ROOT/k8s/infrastructure/security/optio-agents/review-job-admission.yaml" \
  "$ROOT/k8s/optional/factory-review/review-runner-cronjob.yaml"; do
  other="$(grep -oE 'factory-optio-pi@sha256:[a-f0-9]{64}' "$f" | sort -u | grep -vxF "factory-optio-pi@${image#*@}" || true)"
  [ -z "$other" ] || fail "digest d'image différent de la release dans ${f#"$ROOT"/} : $other"
done

if grep -qiE '"[^"]*(token|secret|password|api_?key|credential)[^"]*"[[:space:]]*:' "$release"; then
  fail "clé de type secret dans la release"
fi

echo "OPTIO_PI_RELEASE=PASS"
