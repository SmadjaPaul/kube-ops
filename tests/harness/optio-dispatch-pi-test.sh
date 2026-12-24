#!/usr/bin/env bash
# Partie 4 de optio-dispatch-test.sh : coupe-circuit, merge et vérification Pi, tranche suivante.
set -euo pipefail
exec bash "$(dirname "${BASH_SOURCE[0]}")/optio-dispatch-test.sh" 4
