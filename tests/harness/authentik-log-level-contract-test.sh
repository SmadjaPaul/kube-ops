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

# The expression runs here on each line that the worker's task library writes with the arguments.
arguments="({'body': 'text (with) content'}, 'x')"
task="authentik.stages.email.tasks.send_mail"
while IFS='|' read -r before after; do
  line="{\"event\": \"$before$task$arguments$after\", \"level\": \"error\"}"
  kept=$(EXPR="$expression" perl -pe 's/$ENV{EXPR}/my $m = $&; my $a = $1; $m =~ s{\Q$a\E}{(...)}; $m/e' <<<"$line")
  [[ "$kept" != *content* && "$kept" == *"$before$task(...)${after#)}"* ]] || fail "arguments kept: $before"
done <<'FORMS'
Failed to process message | with unhandled exception.
Message | was skipped.
Failed to post_process_message(|) due to a connection error: closed
Unhandled error during post_process_message(|).  You've found a bug in Dramatiq.
FORMS

echo "AUTHENTIK_LOG_LEVEL=PASS STATIC"
