#!/usr/bin/env bash
# PLT-1190 : serveur MCP d'essai des cartes de choix (port libre, données fictives).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 -I tests/harness/essai-cartes-mcp-test.py
