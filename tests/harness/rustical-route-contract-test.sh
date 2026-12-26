#!/usr/bin/env bash
# PRD-232 : agenda RustiCal, `calendrier` seul sur la Gateway `external` ; `calendar` (CalDAV) reste
# interne. Lecture seule, aucun acces cluster.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
routes="$repo/k8s/optional/rustical/http-route.yaml"
got="$(yq -r '[.metadata.name, (.spec.parentRefs | map(.name) | join(",")), (.spec.hostnames | join(","))] | join(" ")' "$routes" | grep -v '^---$')"
want='rustical internal calendrier.smadja.dev,calendar.smadja.dev
rustical-web external calendrier.smadja.dev'
[[ "$got" == "$want" ]] || { printf 'RUSTICAL_ROUTE_CONTRACT=FAIL reason=routes got=%s\n' "$got" >&2; exit 1; }
echo "RUSTICAL_ROUTE_CONTRACT=PASS"
