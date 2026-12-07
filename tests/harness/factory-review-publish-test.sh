#!/usr/bin/env bash
# PLT-768 : publieur strict du check factory-review, hors réseau.
set -euo pipefail
node --test "$(dirname "${BASH_SOURCE[0]}")/factory-review-publish.mjs"
FACTORY_HARNESS_DIR= node --test "$(dirname "${BASH_SOURCE[0]}")/factory-review-e2e.mjs"
