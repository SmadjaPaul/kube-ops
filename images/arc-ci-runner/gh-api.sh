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

# Read all candidate version files from one immutable commit. Missing files are
# a legitimate 404; every other API/network error makes the inventory unsafe
# for pruning. The caller must omit this repo from drift input on failure.
arc_ci_runner_read_repository() {
  local repo="${1:?repository name required}"
  local destination="${2:?destination directory required}"
  local api="repos/SmadjaPaul/$repo"
  local branch commit error status ok=0 file

  if ! branch="$(gh api "$api" --jq .default_branch 2>/dev/null)" || [[ -z "$branch" ]]; then
    echo "::warning::$repo : branche par defaut illisible, suppression des versions desactivee"
    return 1
  fi
  if ! commit="$(gh api "$api/commits/$branch" --jq .sha 2>/dev/null)" || [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
    echo "::warning::$repo : revision de la branche illisible, suppression des versions desactivee"
    return 1
  fi
  if ! gh api "$api/contents?ref=$commit" --silent >/dev/null 2>&1; then
    echo "::warning::$repo : contenu illisible a $commit, suppression des versions desactivee"
    return 1
  fi
  printf '%s\n' "$commit" >"$destination/.source-commit"

  for file in .node-version .nvmrc .terraform-version .tool-versions mise.toml mise.lock package.json; do
    if error="$(gh api "$api/contents/$file?ref=$commit" -H 'Accept: application/vnd.github.raw' 2>&1 > "$destination/$file")"; then
      ok=1
    else
      rm -f "$destination/$file"
      status="$(arc_ci_runner_gh_error_status "$error")"
      if [[ "$status" != 404 ]]; then
        echo "::warning::$repo/$file : lecture incomplete (HTTP $status), suppression des versions desactivee"
        return 1
      fi
    fi
  done

  # Workflow pins and coupled scripts are read from the same immutable commit
  # as the root version files. This is the contract actually executed by ARC.
  if entries="$(gh api "$api/contents/.github/workflows?ref=$commit" --jq '.[] | select(.type == "file") | .name' 2>&1)"; then
    while IFS= read -r file; do
      [[ "$file" == *.yml || "$file" == *.yaml ]] || continue
      mkdir -p "$destination/workflows"
      if error="$(gh api "$api/contents/.github/workflows/$file?ref=$commit" -H 'Accept: application/vnd.github.raw' 2>&1 >"$destination/workflows/$file")"; then
        ok=1
      else
        rm -f "$destination/workflows/$file"
        status="$(arc_ci_runner_gh_error_status "$error")"
        echo "::warning::$repo/.github/workflows/$file : lecture incomplete (HTTP $status)"
        return 1
      fi
    done <<<"$entries"
  else
    status="$(arc_ci_runner_gh_error_status "$entries")"
    if [[ "$status" != 404 ]]; then
      echo "::warning::$repo/.github/workflows : lecture incomplete (HTTP $status), suppression des versions desactivee"
      return 1
    fi
  fi
  for file in scripts/agent-iac.sh scripts/visual/playwright-version.txt; do
    mkdir -p "$destination/$(dirname "$file")"
    if error="$(gh api "$api/contents/$file?ref=$commit" -H 'Accept: application/vnd.github.raw' 2>&1 >"$destination/$file")"; then
      ok=1
    else
      rm -f "$destination/$file"
      status="$(arc_ci_runner_gh_error_status "$error")"
      if [[ "$status" != 404 ]]; then
        echo "::warning::$repo/$file : lecture incomplete (HTTP $status), suppression des versions desactivee"
        return 1
      fi
    fi
  done

  if [[ "$ok" = 0 ]]; then
    echo "::notice::$repo : aucun fichier de version a la racine de $commit"
  fi
  return 0
}
