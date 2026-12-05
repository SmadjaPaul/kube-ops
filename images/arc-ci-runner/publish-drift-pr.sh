#!/usr/bin/env bash
set -euo pipefail

mode="${1:-publish}"
if [[ "$mode" != prepare && "$mode" != restore && "$mode" != publish ]]; then
  printf 'usage: %s [prepare|restore|publish]\n' "$0" >&2
  exit 2
fi

root="$(git rev-parse --show-toplevel)"
runner_temp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
patch_file="$runner_temp/arc-ci-runner-drift.patch"
paths_file="$runner_temp/arc-ci-runner-drift.paths"
output_file="${GITHUB_OUTPUT:-/dev/null}"
summary_file="${GITHUB_STEP_SUMMARY:-/dev/null}"
repository="${GITHUB_REPOSITORY:-SmadjaPaul/kube-ops}"
files=(images/arc-ci-runner/mise.toml images/arc-ci-runner/mise.lock)

mkdir -p "$runner_temp"

set_output() {
  printf '%s=%s\n' "$1" "$2" >>"$output_file"
}

summary() {
  printf '%s\n' "$1" >>"$summary_file"
}

status_with_artifact() {
  set_output status "$1"
  set_output pr_url ''
  summary "$2 Artifact conservé : arc-ci-runner-drift.patch."
}

if [[ "$mode" == prepare ]]; then
  git -C "$root" diff --binary HEAD -- "${files[@]}" >"$patch_file"
  if [[ ! -s "$patch_file" ]]; then
    : >"$paths_file"
    set_output status no-drift
    set_output branch ''
    set_output pr_url ''
    exit 0
  fi
  git -C "$root" diff --name-only HEAD -- "${files[@]}" | LC_ALL=C sort >"$paths_file"
  patch_hash="$(sha256sum "$patch_file" | cut -c1-16)"
  branch="codex/arc-ci-runner-drift-$patch_hash"
  set_output status prepared
  set_output branch "$branch"
  set_output pr_url ''
  summary "Patch de derive prepare avant toute authentification de publication."
  exit 0
fi

# The patch must be prepared before the optional App-token action. Do not
# regenerate it here: a token-mint failure must leave the prepared artifact.
if [[ ! -s "$patch_file" ]]; then
  set_output status missing-patch
  set_output branch ''
  set_output pr_url ''
  summary "Le patch n'a pas ete prepare avant l'etape de publication."
  exit 1
fi
if [[ ! -s "$paths_file" ]]; then
  set_output status missing-path-list
  set_output branch ''
  set_output pr_url ''
  summary "La liste des chemins du patch manque; aucune publication n'est tentee."
  exit 1
fi

allowed_paths="$(printf '%s\n' "${files[@]}" | LC_ALL=C sort)"
expected_paths="$(cat "$paths_file")"
while IFS= read -r path; do
  if ! grep -Fxq "$path" <<<"$allowed_paths"; then
    set_output status invalid-path-list
    set_output branch ''
    set_output pr_url ''
    summary "Le patch reference un chemin hors perimetre; aucune publication n'est tentee."
    exit 1
  fi
done <<<"$expected_paths"
if [[ -z "$expected_paths" ]]; then
  set_output status missing-path-list
  set_output branch ''
  set_output pr_url ''
  summary "La liste des chemins du patch est vide; aucune publication n'est tentee."
  exit 1
fi

# Replay the same-run patch on a clean exact base before minting credentials.
if [[ "$mode" == restore ]]; then
  if [[ -n "$(git -C "$root" status --porcelain --untracked-files=all)" ]]; then
    echo "Publisher checkout is not clean" >&2
    exit 1
  fi
  git -C "$root" apply --index --check "$patch_file"
  git -C "$root" apply --index "$patch_file"
  actual_paths="$(git -C "$root" diff --cached --name-only HEAD | LC_ALL=C sort)"
  modified_paths="$(git -C "$root" diff --cached --name-only --diff-filter=M HEAD | LC_ALL=C sort)"
  if [[ "$actual_paths" != "$expected_paths" || "$modified_paths" != "$expected_paths" ||
        -n "$(git -C "$root" diff --cached --summary HEAD)" ]]; then
    echo "Publisher patch changes unexpected paths or file types" >&2
    exit 1
  fi
  set_output status restored
  exit 0
fi

patch_hash="$(sha256sum "$patch_file" | cut -c1-16)"
branch="codex/arc-ci-runner-drift-$patch_hash"
set_output branch "$branch"

if [[ -z "${PUBLISH_TOKEN:-}" ]]; then
  status_with_artifact artifact-only "Identite de publication absente; aucun acces distant en ecriture."
  exit 0
fi

export GH_TOKEN="$PUBLISH_TOKEN"
gh auth setup-git >/dev/null

remote_ref="refs/remotes/origin/$branch"

# Every branch recovery path uses this validator. It verifies both the exact
# desired contents of the lock files and that the branch changes no other path.
validate_remote_branch() {
  if ! git fetch --no-tags origin "refs/heads/$branch" >/dev/null 2>&1; then
    return 2
  fi
  if ! fetched_sha="$(git rev-parse --verify FETCH_HEAD 2>/dev/null)" || ! git update-ref "$remote_ref" "$fetched_sha" >/dev/null 2>&1; then
    return 2
  fi
  local remote_paths
  if ! remote_paths="$(git diff --name-only "origin/main...$remote_ref" | LC_ALL=C sort)"; then
    return 2
  fi
  if [[ "$remote_paths" != "$expected_paths" ]] || ! git diff --quiet "$remote_ref" -- "${files[@]}"; then
    return 1
  fi
  return 0
}

branch_collision() {
  status_with_artifact branch-collision "La branche $branch contient des fichiers ou un contenu differents; aucun ecrasement."
}

branch_unavailable() {
  status_with_artifact artifact-only "La branche $branch n'a pas pu etre lue de facon fiable; aucun retry avec force."
}

prs="$(gh pr list --repo "$repository" --head "$branch" --state all --json number,state,url)"
open_pr="$(jq -r '.[] | select(.state == "OPEN") | [.number, .url] | @tsv' <<<"$prs" | head -n 1)"
if [[ -n "$open_pr" ]]; then
  case_status=0
  validate_remote_branch || case_status=$?
  if [[ "$case_status" -eq 1 ]]; then
    branch_collision
    exit 0
  elif [[ "$case_status" -ne 0 ]]; then
    branch_unavailable
    exit 0
  fi
  pr_number="${open_pr%%$'\t'*}"
  pr_url="${open_pr#*$'\t'}"
  set_output status existing
  set_output pr_url "$pr_url"
  summary "La PR ouverte #$pr_number correspond a cette branche validee. Aucun push ni edition."
  exit 0
fi

closed_pr="$(jq -r '.[] | select(.state != "OPEN") | [.number, .state, .url] | @tsv' <<<"$prs" | head -n 1)"
if [[ -n "$closed_pr" ]]; then
  pr_number="${closed_pr%%$'\t'*}"
  status_with_artifact closed-pr "La PR #$pr_number est fermee; aucun reopen automatique."
  exit 0
fi

remote_sha="$(git ls-remote --heads origin "refs/heads/$branch" | awk 'NR == 1 {print $1}')"
if [[ -z "$remote_sha" ]]; then
  git switch --create "$branch" >/dev/null
  git add -- "${files[@]}"
  git -c user.name='ARC drift publisher' -c user.email='arc-drift-publisher@users.noreply.github.com' \
    commit -m 'ci(arc): update runner tool versions from repository contracts' >/dev/null
  if ! git push --set-upstream origin "$branch" >/dev/null 2>&1; then
    # A concurrent publisher may have created the branch. Validate it through
    # the same strict path check before accepting or rejecting the recovery.
    case_status=0
    validate_remote_branch || case_status=$?
    if [[ "$case_status" -eq 1 ]]; then
      branch_collision
    else
      branch_unavailable
    fi
    exit 0
  fi
fi

# Validate both a successful new push and a branch found before the push.
case_status=0
validate_remote_branch || case_status=$?
if [[ "$case_status" -eq 1 ]]; then
  branch_collision
  exit 0
elif [[ "$case_status" -ne 0 ]]; then
  branch_unavailable
  exit 0
fi

body_file="$runner_temp/arc-ci-runner-drift-pr.md"
cat >"$body_file" <<EOF
## Objective

Align the ARC runner tool image with the repository version contracts.

## Changes

Updated only images/arc-ci-runner/mise.toml and its lock from the detected drift: ${MISSING:-not supplied}.

The drift workflow never merges or approves this pull request. Checks run on the immutable App-authored head.

## Reste : preuve RUNTIME

After merge, verify the image rebuild and pin its digest in the runner applications.
EOF

if ! pr_url="$(gh pr create --repo "$repository" --base main --head "$branch" \
  --title 'ci(arc): follow repository toolchain versions' --body-file "$body_file" 2>&1)"; then
  # A concurrent run may have created the PR after the first list query.
  prs="$(gh pr list --repo "$repository" --head "$branch" --state open --json number,url)"
  pr_url="$(jq -r '.[0].url // empty' <<<"$prs")"
  if [[ -z "$pr_url" ]]; then
    status_with_artifact publish-failed "La branche $branch est validee mais la PR n'a pas ete creee."
    printf '%s\n' 'La PR de derive n a pas pu etre creee; voir artifact du patch.' >&2
    exit 1
  fi
  case_status=0
  validate_remote_branch || case_status=$?
  if [[ "$case_status" -eq 1 ]]; then
    branch_collision
    exit 0
  elif [[ "$case_status" -ne 0 ]]; then
    branch_unavailable
    exit 0
  fi
fi

set_output status created
set_output pr_url "$pr_url"
summary "PR de derive creee : $pr_url. Aucun merge ni approbation automatique."
printf 'DRIFT_PR=%s\n' "$pr_url"
