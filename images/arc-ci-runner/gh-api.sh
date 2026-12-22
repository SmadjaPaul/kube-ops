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
  local branch commit error status workflows ok=0 file
  local -a files=(.node-version .nvmrc .terraform-version .tool-versions mise.toml mise.lock
    .config/mise/config.toml .config/mise/mise.lock package.json
    scripts/agent-iac.sh scripts/visual/playwright-version.txt)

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

  # Workflows pin tool versions too. A repository without any is a plain 404.
  if workflows="$(gh api "$api/contents/.github/workflows?ref=$commit" \
    --jq '.[] | select(.type == "file") | .path' 2>"$destination/.gh-error")"; then
    while IFS= read -r file; do
      if [[ "$file" =~ ^\.github/workflows/[A-Za-z0-9._-]+\.ya?ml$ ]]; then files+=("$file"); fi
    done <<<"$workflows"
  else
    status="$(arc_ci_runner_gh_error_status "$(<"$destination/.gh-error")")"
    if [[ "$status" != 404 ]]; then
      echo "::warning::$repo/.github/workflows : lecture incomplete (HTTP $status), suppression des versions desactivee"
      return 1
    fi
  fi
  rm -f "$destination/.gh-error"

  for file in "${files[@]}"; do
    mkdir -p "$destination/$(dirname "$file")"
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

  if [[ "$ok" = 0 ]]; then
    echo "::notice::$repo : aucun fichier de version a la racine de $commit"
  fi
  return 0
}
