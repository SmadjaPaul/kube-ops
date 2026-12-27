#!/usr/bin/env bash
# PLT-1133 : relevé des coûts sur des réponses d'exemple (python3 et openssl, sans réseau).
set -euo pipefail
cd "$(dirname "$0")/../.."
PYTHONDONTWRITEBYTECODE=1 python3 -I tests/harness/finops-collecte-test.py
echo "finops collecte contract ok"
