#!/usr/bin/env bash
# PRD-155 : depot public, un job de PR lit tout ce que son runner monte. Aucun nom e2e dans un scale
# set ARC, aucun Secret dans le pod du scale set de PR, aucun mot de passe e2e dans un workflow qui y
# tourne. Les comptes e2e restent actifs, dans family, sans mot de passe dans Git.
# Niveau de preuve : STATIC. Aucun cluster n'est appele.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "PR_RUNNER_E2E_SECRETS=FAIL: $*" >&2; exit 1; }

e2e="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/qa-e2e-user.yaml"
for u in e2e-user e2e-user-secondary; do
  blk=$(awk -v u="$u" '$0 ~ "id: "u"$" {f=1; next} f && /^  - id:/ {exit} f' "$e2e")
  [ -n "$blk" ] || fail "compte $u absent de qa-e2e-user.yaml"
  grep -Fq 'is_active: true' <<<"$blk" || fail "$u : compte actif requis"
  grep -Fq 'name, "family"' <<<"$blk" || fail "$u : groupe family requis"
  grep -Eq 'password: !Env ' <<<"$blk" || fail "$u : mot de passe depuis l'environnement uniquement"
done

pr=k8s/optional/github-actions-arc-kube-ops-pr
no_e2e_in_pr_runner() { # <repertoire du depot>
  local dir flow
  [ -f "$1/$pr/runner-application.yaml" ] || return 1
  if grep -qE 'secretKeyRef|secretRef|secretName:|secret:' "$1/$pr/runner-application.yaml"; then return 1; fi
  while IFS= read -r dir; do
    if grep -rqiE 'e2e-credentials|E2E_[A-Z_]*PASSWORD|e2e-secret|(name|key|secretName): *[a-z-]*e2e' "$dir"; then return 1; fi
  done < <(find "$1/k8s/optional" -maxdepth 1 -type d -name 'github-actions-arc*')
  for flow in "$1"/.github/workflows/*.y*ml; do
    grep -qE 'runs-on:.*kube-ops-pr-ci-arc' "$flow" || continue
    if grep -qE '\$\{\{[^}]*secrets[^}]*E2E|e2e-credentials' "$flow"; then return 1; fi
  done
}
no_e2e_in_pr_runner "$repo" || fail "mot de passe e2e lisible depuis un runner de PR"

# Fixtures negatives : volume de Secret, ExternalSecret e2e, secret GitHub dans le workflow.
neg="$(mktemp -d "${TMPDIR:-/tmp}/pr-runner-e2e.XXXXXX")"
trap 'rm -rf "$neg"' EXIT
for c in reference volume externalsecret workflow; do
  mkdir -p "$neg/$c/k8s/optional" "$neg/$c/.github/workflows"
  cp -R "$repo/$pr" "$neg/$c/k8s/optional/"
  printf 'jobs:\n  essai:\n    runs-on: kube-ops-pr-ci-arc\n    env:\n' >"$neg/$c/.github/workflows/essai.yaml"
done
echo '              - {name: creds, secret: {secretName: autre}}' >>"$neg/volume/$pr/runner-application.yaml"
echo 'metadata: {name: arc-e2e, namespace: arc-runners-kube-ops-pr}' >"$neg/externalsecret/$pr/copie.yaml"
# shellcheck disable=SC2016 # expression GitHub litterale
echo '      E2E_PASSWORD: ${{ secrets.E2E_PASSWORD }}' >>"$neg/workflow/.github/workflows/essai.yaml"
no_e2e_in_pr_runner "$neg/reference" || fail "fixture de reference refusee"
for c in volume externalsecret workflow; do
  if no_e2e_in_pr_runner "$neg/$c"; then fail "fixture $c non detectee"; fi
done
echo "PR_RUNNER_E2E_SECRETS=PASS"
