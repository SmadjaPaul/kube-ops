#!/usr/bin/env bash
# Variables and sourced functions are exercised by the extracted planner; jq uses literal $variables.
# shellcheck disable=SC1091,SC2034,SC2016
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Exercise the real jq definitions and planning function with a filtered Linear fixture.
sed -n "/^readonly JQ_COMMON='/,/^'$/p" "$root/scripts/optio/dispatch.sh" > "$tmp/functions"
sed -n '/^plan_canceled_tickets() {/,/^}$/p' "$root/scripts/optio/dispatch.sh" >> "$tmp/functions"
source "$tmp/functions"
work_dir="$tmp"; repo_url='https://github.com/SmadjaPaul/kube-ops'; errors=0
linear_canceled_query='query OptioCanceled($filter: IssueFilter) { issues(filter: $filter, first: 30) { nodes { identifier canceledAt state { type } } } }'
jq -n '[range(1;32) | {id: ("task-" + tostring), title: ("[PLT-" + tostring + "] travail"), state:"running", createdAt:"2026-12-01T00:00:00Z"}]' > "$tmp/tasks.json"
linear_send() {
  if [ "${FAIL_SECOND:-0}" = 1 ] && jq -e '[.variables.filter.or[].and[] | .number.in[]?] | index(9) != null' "$1" >/dev/null; then
    errors=$((errors + 1))
    return 1
  fi
  HTTP_BODY="$tmp/linear-answer.json"
  jq '{data:{issues:{nodes:[.variables.filter.or[] | .and | add | .team.key.eq as $team | .number.in[] | {identifier:($team + "-" + tostring), canceledAt:"2026-12-02T00:00:00Z", state:{type: (if . == 9 then "canceled" else "started" end)}}]}}}' "$1" > "$HTTP_BODY"
}
plan_canceled_tickets
jq -e 'length == 1 and .[0].id == "task-9"' "$tmp/canceled-tickets.json" >/dev/null
FAIL_SECOND=1
plan_canceled_tickets
jq -e 'length == 0' "$tmp/canceled-tickets.json" >/dev/null
[ "$errors" -eq 1 ]
printf 'OPTIO_CANCELED_PAGINATION=PASS\n'
