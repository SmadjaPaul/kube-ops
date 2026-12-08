#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
case "${1:-help}" in
  init)
    if [[ -e .env || -L .env ]]; then
      echo "Local configuration already exists; not overwriting it."
    else
      command -v openssl >/dev/null || { echo "openssl required"; exit 1; }
      # Generate fresh local credentials without displaying them.
      (set -o noclobber; printf 'POSTGRES_PASSWORD=%s\nAUTH_SECRET=%s\nENCRYPTION_SECRET=%s\nFLAG_DISABLE_SIGNUPS=false\n' "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" > .env)
      chmod 600 .env
      echo "Local configuration created."
    fi
    ;;
  up|down|status|check)
    command -v docker >/dev/null || { echo "Docker CLI required; check an approved local container runtime."; exit 1; }
    docker compose version >/dev/null
    [[ -f .env && ! -L .env ]] || { echo "Run bash local.sh init first."; exit 1; }
    # Never act on a remote Docker context.
    context="$(docker context show)"
    endpoint="$(docker context inspect "$context" --format '{{.Endpoints.docker.Host}}')"
    [[ -z "${DOCKER_HOST:-}" && -z "${DOCKER_CONTEXT:-}" && "$endpoint" == unix://* ]] || { echo "Refusing non-local or overridden Docker context."; exit 1; }
    case "$1" in
      up) docker compose up -d --wait --wait-timeout 180; echo "Open http://localhost:3000" ;;
      down) docker compose down ;; # retains volumes
      status) docker compose ps ;;
      check) docker compose config --quiet; curl --fail --silent --show-error --max-time 10 http://127.0.0.1:3000/api/health ;;
    esac
    ;;
  *) echo "Usage: bash local.sh {init|up|status|check|down}" ;;
esac
