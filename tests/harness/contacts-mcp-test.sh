#!/usr/bin/env bash
# PLT-1155 : adaptateur MCP de contacts, serveur CardDAV fictif local (port libre, aucune donnee reelle).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 -I tests/harness/contacts-mcp-test.py
