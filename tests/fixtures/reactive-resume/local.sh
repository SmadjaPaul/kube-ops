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
    [[ -f .env && ! -L .env ]] || { echo "Run bash local.sh init first."; exit 1; }
    # Never act on a remote Docker context.
    context="$(docker context show)"
    endpoint="$(docker context inspect "$context" --format '{{.Endpoints.docker.Host}}')"
    [[ -z "${DOCKER_HOST:-}" && -z "${DOCKER_CONTEXT:-}" && "$endpoint" == unix://* ]] || { echo "Refusing non-local or overridden Docker context."; exit 1; }
    is_compose_v2() {
      local version prerelease identifier
      version="$("$@" version --short 2>/dev/null)" || return 1
      [[ "$version" =~ ^v?2\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-([0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*))?(\+([0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*))?$ ]] || return 1
      prerelease="${BASH_REMATCH[4]:-}"
      [[ -n "$prerelease" ]] || return 0
      IFS='.' read -r -a identifiers <<< "$prerelease"
      for identifier in "${identifiers[@]}"; do
        if [[ "$identifier" =~ ^[0-9]+$ && "$identifier" == 0* && ${#identifier} -gt 1 ]]; then
          return 1
        fi
      done
      return 0
    }
    if is_compose_v2 docker compose; then
      compose() { DOCKER_CONTEXT="$context" docker compose "$@"; }
    elif command -v docker-compose >/dev/null 2>&1 && is_compose_v2 docker-compose; then
      # Pin the standalone Compose v2 binary to the already-validated context.
      compose() { DOCKER_CONTEXT="$context" docker-compose "$@"; }
    else
      echo "Docker Compose v2 required; install or enable the Docker Compose plugin." >&2
      exit 1
    fi
    case "$1" in
      up) compose up -d --wait --wait-timeout 180; echo "Open http://localhost:3000" ;;
      down) compose down ;; # retains volumes
      status) compose ps ;;
      check) compose config --quiet; curl --fail --silent --show-error --max-time 10 http://127.0.0.1:3000/api/health ;;
    esac
    ;;
  *) echo "Usage: bash local.sh {init|up|status|check|down}" ;;
esac
