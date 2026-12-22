#!/usr/bin/env bash
# PLT-694 : lecture et écriture du mergeur factory, hors réseau.
set -euo pipefail
node --test "$(dirname "${BASH_SOURCE[0]}")/factory-merge.mjs" "$(dirname "${BASH_SOURCE[0]}")/factory-merge-registry.mjs" "$(dirname "${BASH_SOURCE[0]}")/factory-merge-all-repos.mjs" "$(dirname "${BASH_SOURCE[0]}")/factory-merge-sensitive.mjs"
