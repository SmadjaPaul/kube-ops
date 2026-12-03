#!/usr/bin/env bash

# Extract the HTTP status from a GitHub CLI diagnostic without exposing the
# diagnostic itself. Unknown formats must be treated as incomplete reads.
arc_ci_runner_gh_error_status() {
  local diagnostic="${1-}"
  if [[ "$diagnostic" =~ HTTP[[:space:]]+([0-9]{3}) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf '000\n'
  fi
}
