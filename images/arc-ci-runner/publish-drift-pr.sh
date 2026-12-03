#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
runner_temp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
patch_file="$runner_temp/arc-ci-runner-drift.patch"
output_file="${GITHUB_OUTPUT:-/dev/null}"
summary_file="${GITHUB_STEP_SUMMARY:-/dev/null}"
repository="${GITHUB_REPOSITORY:-SmadjaPaul/kube-ops}"
files=(images/arc-ci-runner/mise.toml images/arc-ci-runner/mise.lock)

mkdir -p "$runner_temp"
git -C "$root" diff --binary HEAD -- "${files[@]}" >"$patch_file"

set_output() {
  printf '%s=%s\n' "$1" "$2" >>"$output_file"
}

summary() {
  printf '%s\n' "$1" >>"$summary_file"
}

if [[ ! -s "$patch_file" ]]; then
  set_output status no-drift
  set_output branch ''
  set_output pr_url ''
  exit 0
fi

patch_hash="$(sha256sum "$patch_file" | cut -c1-16)"
branch="codex/arc-ci-runner-drift-$patch_hash"
set_output branch "$branch"

# No publisher credentials means no write attempt. The caller uploads this exact
# patch so the detected change remains reviewable until a narrowly scoped App exists.
if [[ -z "${PUBLISH_TOKEN:-}" ]]; then
  set_output status artifact-only
  set_output pr_url ''
  summary "Dérive prête, mais l’identité de publication dédiée est absente. Artifact : arc-ci-runner-drift.patch."
  exit 0
fi

export GH_TOKEN="$PUBLISH_TOKEN"
gh auth setup-git >/dev/null

prs="$(gh pr list --repo "$repository" --head "$branch" --state all --json number,state,url)"
open_pr="$(jq -r '.[] | select(.state == "OPEN") | [.number, .url] | @tsv' <<<"$prs" | head -n 1)"
if [[ -n "$open_pr" ]]; then
  pr_number="${open_pr%%$'\t'*}"
  pr_url="${open_pr#*$'\t'}"
  set_output status existing
  set_output pr_url "$pr_url"
  summary "Une PR de dérive existe déjà pour ce contenu : #$pr_number ($pr_url). Aucun push ni édition de PR."
  exit 0
fi

closed_pr="$(jq -r '.[] | select(.state != "OPEN") | [.number, .state, .url] | @tsv' <<<"$prs" | head -n 1)"
if [[ -n "$closed_pr" ]]; then
  pr_number="${closed_pr%%$'\t'*}"
  set_output status closed-pr
  set_output pr_url ''
  summary "Une PR de dérive #$pr_number a été fermée pour ce contenu. Aucun reopen automatique; patch conservé en artifact."
  exit 0
fi

remote_ref="refs/remotes/origin/$branch"
remote_sha="$(git ls-remote --heads origin "refs/heads/$branch" | awk 'NR == 1 {print $1}')"
if [[ -n "$remote_sha" ]]; then
  if ! git fetch --no-tags origin "refs/heads/$branch:$remote_ref" >/dev/null 2>&1; then
    set_output status artifact-only
    set_output pr_url ''
    summary "La branche $branch est apparue pendant la lecture. Aucun push; patch conservé en artifact."
    exit 0
  fi
  remote_paths="$(git diff --name-only origin/main..."$remote_ref" | LC_ALL=C sort)"
  expected_paths="$(printf '%s\n' "${files[@]}" | LC_ALL=C sort)"
  if ! git diff --quiet "$remote_ref" -- "${files[@]}" || [[ "$remote_paths" != "$expected_paths" ]]; then
    set_output status branch-collision
    set_output pr_url ''
    summary "La branche $branch contient un travail différent ou des fichiers supplémentaires. Aucun push ni écrasement; patch conservé en artifact."
    exit 0
  fi
else
  git switch --create "$branch" >/dev/null
  git add -- "${files[@]}"
  git -c user.name='ARC drift publisher' -c user.email='arc-drift-publisher@users.noreply.github.com' \
    commit -m 'ci(arc): update runner tool versions from repository contracts' >/dev/null
  if ! git push --set-upstream origin "$branch" >/dev/null 2>&1; then
    if ! git fetch --no-tags origin "refs/heads/$branch:$remote_ref" >/dev/null 2>&1; then
      set_output status artifact-only
      set_output pr_url ''
      summary "Le push de la branche $branch a échoué. Aucun retry avec force; patch conservé en artifact."
      exit 0
    fi
    if ! git diff --quiet "$remote_ref" -- "${files[@]}"; then
      set_output status branch-collision
      set_output pr_url ''
      summary "Une exécution concurrente ou un humain a publié un contenu différent sur $branch. Aucun overwrite; patch conservé en artifact."
      exit 0
    fi
  fi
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
  # A concurrent run may have created the same PR between the list and create calls.
  prs="$(gh pr list --repo "$repository" --head "$branch" --state open --json number,url)"
  pr_url="$(jq -r '.[0].url // empty' <<<"$prs")"
  if [[ -z "$pr_url" ]]; then
    set_output status publish-failed
    set_output pr_url ''
    summary "La branche $branch est prête, mais la PR na pas pu être créée. L’artifact contient le patch."
    printf '%s\n' 'La PR de derive na pas pu etre creee; voir artifact du patch.' >&2
    exit 1
  fi
fi

set_output status created
set_output pr_url "$pr_url"
summary "PR de dérive créée : $pr_url. Aucun merge ni approbation automatique."
printf 'DRIFT_PR=%s\n' "$pr_url"
