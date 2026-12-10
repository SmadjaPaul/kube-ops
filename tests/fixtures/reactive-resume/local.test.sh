#!/usr/bin/env bash
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cp "$source_dir/local.sh" "$tmp/local.sh"
touch "$tmp/.env"

cat > "$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == compose && "${2:-}" == version ]]; then
  [[ "${FAKE_PLUGIN:-0}" == 1 ]] || exit 1
  printf "%s\n" "${FAKE_PLUGIN_VERSION:-v2.39.0}"
  exit
fi
if [[ "${1:-}" == context && "${2:-}" == show ]]; then
  printf '%s\n' "${FAKE_CONTEXT:-local-test}"
  exit
fi
if [[ "${1:-}" == context && "${2:-}" == inspect ]]; then
  printf '%s\n' "${FAKE_ENDPOINT:-unix:///var/run/docker.sock}"
  exit
fi
if [[ "${1:-}" == compose ]]; then
  printf 'plugin|%s\n' "${*:2}" >> "$CALLS"
  exit
fi
exit 2
STUB

cat > "$tmp/bin/docker-compose" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == version ]]; then
  printf "%s\n" "${FAKE_STANDALONE_VERSION:-2.39.0}"
  exit
fi
printf 'standalone|%s|%s\n' "${DOCKER_CONTEXT:-}" "$*" >> "$CALLS"
STUB
chmod +x "$tmp/bin/docker" "$tmp/bin/docker-compose"

export PATH="$tmp/bin:$PATH"
export CALLS="$tmp/calls"
export FAKE_CONTEXT=local-test
unset DOCKER_HOST DOCKER_CONTEXT

# Prefer the Docker CLI plugin when it is available.
FAKE_PLUGIN=1 bash "$tmp/local.sh" status >/dev/null
grep -qx 'plugin|ps' "$CALLS"

# Fall back to the standalone Compose v2 binary and pin the validated context.
: > "$CALLS"
FAKE_PLUGIN=0 bash "$tmp/local.sh" up >/dev/null
grep -qx 'standalone|local-test|up -d --wait --wait-timeout 180' "$CALLS"

# Accept valid SemVer prerelease/build metadata.
: > "$CALLS"
FAKE_PLUGIN=0 FAKE_STANDALONE_VERSION=2.39.0-rc.1+build.5 bash "$tmp/local.sh" status >/dev/null
grep -qx 'standalone|local-test|ps' "$CALLS"

# Reject v1 and malformed SemVer before invoking either Compose command.
for invalid_version in \
  1.29.2 \
  unknown \
  2.39.0-a..b \
  2.39.0+build+extra \
  2.39.0-01 \
  2.39.0- \
  2.39.0+; do
  : > "$CALLS"
  if FAKE_PLUGIN=0 FAKE_STANDALONE_VERSION="$invalid_version" bash "$tmp/local.sh" status >/dev/null 2>&1; then
    echo "invalid standalone Compose version was accepted: $invalid_version" >&2
    exit 1
  fi
  [[ ! -s "$CALLS" ]] || { echo "standalone Compose was invoked for $invalid_version" >&2; exit 1; }

  : > "$CALLS"
  if FAKE_PLUGIN=1 FAKE_PLUGIN_VERSION="$invalid_version" FAKE_STANDALONE_VERSION="$invalid_version" bash "$tmp/local.sh" status >/dev/null 2>&1; then
    echo "invalid Compose plugin and standalone versions were accepted: $invalid_version" >&2
    exit 1
  fi
  [[ ! -s "$CALLS" ]] || { echo "Compose was invoked for $invalid_version" >&2; exit 1; }
done

# Reject remote contexts and environment overrides before invoking Compose.
: > "$CALLS"
if FAKE_PLUGIN=1 FAKE_ENDPOINT=tcp://remote.invalid:2376 bash "$tmp/local.sh" status >/dev/null 2>&1; then
  echo "remote context was accepted" >&2
  exit 1
fi
if DOCKER_HOST=tcp://remote.invalid:2376 FAKE_PLUGIN=1 bash "$tmp/local.sh" status >/dev/null 2>&1; then
  echo "DOCKER_HOST override was accepted" >&2
  exit 1
fi
if DOCKER_CONTEXT=remote FAKE_PLUGIN=1 bash "$tmp/local.sh" status >/dev/null 2>&1; then
  echo "DOCKER_CONTEXT override was accepted" >&2
  exit 1
fi
[[ ! -s "$CALLS" ]]

echo "LOCAL_COMPOSE_TEST=PASS"
