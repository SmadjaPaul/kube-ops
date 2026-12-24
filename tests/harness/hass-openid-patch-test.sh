#!/usr/bin/env bash
# PRD-87b : garde de hass-openid. tests/fixtures/hass-openid/ui_views.py est le fichier amont du commit
# epingle : le script prouve sur ce code que l'origine de la requete est transmise a indieauth (HA 2026.11+)
# et omise avant. Echoue si le commit ou le fichier change sans revue.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="$ROOT/k8s/applications/automation/hassio"
FIXTURE="$ROOT/tests/fixtures/hass-openid/ui_views.py"
REVIEWED_COMMIT="411894c77e2dbe67c397dc04fff224f56d4bc71b" # tag 1.4.5
ARCHIVE_SHA256="f1b7688906be504b5f3c772fbfeec6c8877d4a429c115e28443e9900dd950542"
UI_VIEWS_SHA256="858d760fe9f52456cf3840f6ecd703234ed756bef244f4a593e32edc8950c807"
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
fail() { echo "FAIL: $*" >&2; exit 1; }
sts="$APP/statefulset.yaml"

grep -q "value: ${REVIEWED_COMMIT}\$" "$sts" || fail "OPENID_COMMIT a change : revoir ui_views.py amont puis mettre a jour la fixture et les sha256"
grep -q "archive/${REVIEWED_COMMIT}.tar.gz" "$sts" || fail "URL de l'archive != OPENID_COMMIT"
grep -q "value: ${ARCHIVE_SHA256}\$" "$sts" || fail "sha256 de l'archive absent du statefulset"
grep -q "value: ${UI_VIEWS_SHA256}\$" "$sts" || fail "sha256 de ui_views.py absent du statefulset"
grep -qF 'echo "$OPENID_UI_VIEWS_SHA256  /config/custom_components/openid/ui_views.py" | sha256sum -c -' "$sts" || fail "ui_views.py non verifie au demarrage"
[ "$(sha "$FIXTURE")" = "$UI_VIEWS_SHA256" ] || fail "fixture != ui_views.py amont epingle"

python3 -I "$ROOT/tests/harness/hass-openid-origin-test.py" "$FIXTURE"

echo "hass-openid-patch-test: PASS"
