#!/usr/bin/env bash
# Partie 3 de optio-dispatch-test.sh : vérification RUNTIME, tâches figées et défauts du 01/12.
set -euo pipefail
exec bash "$(dirname "${BASH_SOURCE[0]}")/optio-dispatch-test.sh" 3
