#!/usr/bin/env bash
# Partie 2 de optio-dispatch-test.sh : quotas, reprises de PR et rejets.
set -euo pipefail
exec bash "$(dirname "${BASH_SOURCE[0]}")/optio-dispatch-test.sh" 2
