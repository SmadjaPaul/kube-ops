#!/usr/bin/env bash
# PLT-768 : signataire de la voie de revue locale, hors réseau.
set -euo pipefail
node --test "$(dirname "${BASH_SOURCE[0]}")/local-review-sign.mjs"
