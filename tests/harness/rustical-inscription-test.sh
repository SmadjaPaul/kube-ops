#!/usr/bin/env bash
# PLT-1155 : inscription des jetons de l'assistant dans RustiCal, base SQLite fictive (mktemp, aucun reseau).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 -I tests/harness/rustical-inscription-test.py
