#!/usr/bin/env bash
# Montée Optio 0.30.0 : un check `neutral` n'est jamais un verdict favorable pour le mergeur, hors réseau.
set -euo pipefail
node --test "$(dirname "${BASH_SOURCE[0]}")/optio-neutral-check.mjs"
