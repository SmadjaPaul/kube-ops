#!/usr/bin/env bash
# PRD-243 à PRD-245 : serveur MCP « vie courante » (port libre, données inventées).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 -I tests/harness/vie-courante-mcp-test.py
