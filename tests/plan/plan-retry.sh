#!/usr/bin/env bash
# Rejoue le calcul du plan quand le rendu est impossible sur un incident reseau transitoire
# (« 618 jwt:expired » du CDN GitHub, 5xx, timeout) : un rc 2 n'est pas un verdict.
# Mots-cles repris de scripts/lib/render-cache.sh (PLT-652), ou le CDN GitHub en est absent.
set -uo pipefail
real_py="${PLAN_PYTHON_REAL:-python3}"
attempt=1
while :; do
  out="$("$real_py" "$@" 2>&1)"; rc=$?
  [ "$rc" -eq 2 ] || break
  grep -qiE '618 jwt:expired|429 Too Many Requests|500 Internal Server Error|502 Bad Gateway|status code (429|500|502|503|504):|context deadline exceeded|503 Service Unavailable|504 Gateway Timeout|TLS handshake timeout|i/o timeout|connection reset by peer|connection refused|unexpected EOF|no such host' <<<"$out" || break
  [ "$attempt" -lt "${PLAN_RETRY_ATTEMPTS:-6}" ] || break
  attempt=$((attempt + 1)); sleep "${PLAN_RETRY_SLEEP:-15}"
done
printf '%s\n' "$out"; exit "$rc"
