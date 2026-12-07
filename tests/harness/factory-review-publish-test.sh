#!/usr/bin/env bash
# PLT-768 : publieur strict du check factory-review, hors réseau.
set -euo pipefail
node --test "$(dirname "${BASH_SOURCE[0]}")/factory-review-publish.mjs"
