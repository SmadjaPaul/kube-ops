#!/usr/bin/env bash
# PLT-694 : sonde serveur du mergeur factory, hors réseau.
set -euo pipefail
node --test "$(dirname "${BASH_SOURCE[0]}")/factory-merge-probe.mjs"
