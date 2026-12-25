#!/usr/bin/env bash
# Authentik server and worker run at the `warning` log level, set in one place.
# Alloy keeps the name and the error of the mail task.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fail() { echo "AUTHENTIK_LOG_LEVEL=FAIL $*" >&2; exit 1; }

auth=k8s/infrastructure/auth/authentik
level=$(yq '.authentik.log_level' "$auth/values.yaml")
[ "$level" = warning ] || fail "log_level is $level, expected warning"
if other=$(grep -rn "AUTHENTIK_LOG_LEVEL" "$auth"); then
  fail "second place for the log level: $other"
fi

config=$(yq '.alloy.configMap.content' k8s/infrastructure/monitoring/alloy/values.yaml)
pods=$(awk '/loki.process "pods"/,/forward_to/' <<<"$config")
stage=$(awk '/\|= "authentik.stages.email.tasks.send_mail/,/replace  /' <<<"$pods")
grep -qF '{namespace="auth", container="worker"}' <<<"$stage" || fail "mail task selector not found"
expression=$(sed -n 's/.*expression = `\(.*\)`$/\1/p' <<<"$stage")
[ -n "$expression" ] || fail "mail task expression not found"

# The expression runs here on a line shaped like the worker's.
line='{"event": "Failed to process message authentik.stages.email.tasks.send_mail({'"'body'"': '"'"'text (with) content'"'"'}, '"'x'"') with unhandled exception.", "exception": [{"exc_value": "(451, temporary)"}], "level": "error"}'
found=$(EXPR="$expression" perl -ne 'print $1 if /$ENV{EXPR}/' <<<"$line")
[ "$found" = "({'body': 'text (with) content'}, 'x')" ] || fail "arguments not matched as a whole: $found"

echo "AUTHENTIK_LOG_LEVEL=PASS STATIC"
