#!/usr/bin/env bash
# PLT-627 : porte d'inscription des tests bash : chacun est joué en CI, ou porte une raison écrite.
#
# Un test que la CI n'appelle pas ne prouve rien sur une PR. La liste locale
# (scripts/check-bash-tests.list) ne vaut donc pas inscription, une simple mention non plus.
# Contrôlés : tests/harness/*-test.sh, tests/agent-guard/*-test.sh et la liste locale.
#
# Joué en CI :
#   - une ligne de scripts/check-bash-tests-ci.list ;
#   - une commande `bash <chemin>` d'un workflow (.github/workflows/) ou d'un sous-check npm que
#     `npm run check` atteint ;
#   - une commande `bash <chemin>` d'un script ou d'un test lui-même joué en CI.
# Sinon : scripts/check-bash-tests.exemptions.tsv, <chemin><TAB><raison>.
#
# Statique : aucun réseau, aucune écriture dans le dépôt, aucun port fixe.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
list_rel="scripts/check-bash-tests.list"
ci_list_rel="scripts/check-bash-tests-ci.list"
exemptions_rel="scripts/check-bash-tests.exemptions.tsv"

fail() {
  echo "HARNESS_TEST_REGISTRATION=FAIL $*" >&2
  exit 1
}

command -v node >/dev/null 2>&1 || fail "reason=node_required"

entries() { # <liste> : ses chemins, sans commentaire ni ligne vide
  if [[ -f "$1" ]]; then sed -e 's/#.*//' -e 's/[[:space:]]//g' "$1" | sed '/^$/d'; fi
}

# npm_check_commands <package.json> : les commandes que `npm run check` atteint.
npm_check_commands() {
  node -e '
    const s = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).scripts || {};
    const seen = new Set();
    const go = (n) => {
      if (seen.has(n) || !s[n]) return;
      seen.add(n);
      console.log(s[n]);
      for (const w of s[n].split(/[\s,]+/)) go(w);
    };
    go("check");' "$1"
}

# bash_calls : lit du texte, écrit chaque script appelé par une commande `bash <chemin>`. Un commentaire,
# un filtre `paths:` ou un message qui cite un test n'est pas un appel.
bash_calls() {
  { grep -vE '^[[:space:]]*#' || true; } |
    { grep -oE "(^|run:|&&|;|\()[[:space:]]*([A-Z_]+=[^[:space:]]+[[:space:]]+)*bash[[:space:]]+(scripts|tests)/[A-Za-z0-9._/-]+\.sh" || true; } |
    sed -E 's/.*bash[[:space:]]+//'
}

# played_in_ci <racine> : chaque script joué en CI, appels en cascade compris.
played_in_ci() {
  local root="$1" path file
  local -a queue=()
  local -A seen=()
  mapfile -t queue < <(
    entries "$root/$ci_list_rel"
    npm_check_commands "$root/package.json" | bash_calls
    for file in "$root"/.github/workflows/*.y*ml; do
      if [[ -f "$file" ]]; then bash_calls <"$file"; fi
    done
  )
  while ((${#queue[@]})); do
    path="${queue[0]}"
    queue=("${queue[@]:1}")
    if [[ -n "${seen[$path]:-}" || ! -f "$root/$path" ]]; then continue; fi
    seen[$path]=1
    printf '%s\n' "$path"
    while IFS= read -r file; do queue+=("$file"); done < <(bash_calls <"$root/$path")
  done
}

# check_root <racine> <dossier de travail> : un motif par problème ; code 1 si la porte refuse.
check_root() {
  local root="$1" work="$2" problems=0 path reason
  mkdir -p "$work"
  played_in_ci "$root" | sort -u >"$work/played"
  : >"$work/exempted"

  # 1. Chaque exemption vise un test réel, a une raison et sert encore.
  while IFS=$'\t' read -r path reason || [[ -n "$path" ]]; do
    if [[ -z "$path" || "${path:0:1}" == "#" ]]; then continue; fi
    if [[ -z "${reason//[[:space:]]/}" ]]; then
      echo "reason=exemption_without_reason path=$path"
    elif [[ ! -f "$root/$path" ]]; then
      echo "reason=missing_exempted_test path=$path"
    elif grep -qxF -- "$path" "$work/played"; then
      echo "reason=stale_exemption path=$path"
    else
      printf '%s\n' "$path" >>"$work/exempted"
      continue
    fi
    problems=$((problems + 1))
  done < <(cat "$root/$exemptions_rel" 2>/dev/null)

  # 2. Chaque test existe et il est joué en CI ou exempté.
  while IFS= read -r path; do
    if [[ ! -f "$root/$path" ]]; then
      echo "reason=missing_listed_test path=$path"
    elif grep -qxF -- "$path" "$work/played" "$work/exempted"; then
      continue
    else
      echo "reason=not_played_in_ci path=$path"
    fi
    problems=$((problems + 1))
  done < <(
    {
      entries "$root/$list_rel"
      cd "$root" && find tests/harness tests/agent-guard -maxdepth 1 -type f -name '*-test.sh' 2>/dev/null
    } | sort -u
  )
  return $((problems > 0 ? 1 : 0))
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/harness-test-registration.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# --- le dépôt réel ---------------------------------------------------------------
if ! problems="$(check_root "$repo_root" "$tmp/real")"; then
  fail "$(printf '%s' "$problems" | tr '\n' ' ')"
fi

# --- fixtures --------------------------------------------------------------------
fixture="$tmp/fixture"
orphan="tests/harness/fixture-test.sh"

reset_fixture() {
  rm -rf "$fixture"
  mkdir -p "$fixture/tests/harness" "$fixture/scripts" "$fixture/.github/workflows"
  printf '#!/usr/bin/env bash\n' >"$fixture/$orphan"
  printf '{"scripts":{"check":"node run.mjs check:a","check:a":"bash scripts/a.sh","check:local":"bash %s"}}\n' \
    "$orphan" >"$fixture/package.json"
  printf 'true\n' >"$fixture/scripts/a.sh"
  : >"$fixture/$list_rel"
  : >"$fixture/$ci_list_rel"
  : >"$fixture/$exemptions_rel"
}

expect() { # <nom> <accepté|motif attendu>
  local out rc=0
  out="$(check_root "$fixture" "$tmp/work-$1" 2>&1)" || rc=$?
  if [[ "$2" == accepté ]]; then
    ((rc == 0)) || fail "reason=fixture_rejected case=$1 out=$out"
  else
    [[ "$rc" == 1 && "$out" == *"reason=$2 path="* ]] || fail "reason=fixture_accepted case=$1 want=$2 out=$out"
  fi
}

# Seul un script local appelle le test : refusé.
reset_fixture
expect orphelin not_played_in_ci
printf '%s\n' "$orphan" >"$fixture/$list_rel"
expect liste-locale not_played_in_ci
# Une mention n'est pas un appel.
printf '# bash %s\necho "voir bash %s"\n' "$orphan" "$orphan" >"$fixture/scripts/a.sh"
printf 'on:\n  pull_request:\n    paths:\n      - %s\n# run: bash %s\n' "'$orphan'" "$orphan" >"$fixture/.github/workflows/w.yaml"
expect mention not_played_in_ci

# Les trois formes d'appel en CI : acceptées.
reset_fixture
printf '%s\n' "$orphan" >"$fixture/$ci_list_rel"
expect liste-ci accepté
reset_fixture
printf '      - run: bash %s\n' "$orphan" >"$fixture/.github/workflows/w.yaml"
expect workflow accepté
reset_fixture
printf 'TOOL="x" bash %s\n' "$orphan" >"$fixture/scripts/a.sh"
expect cascade accepté

# Exemptions : raison obligatoire, refusée si elle ne sert plus.
reset_fixture
printf '%s\traison de fixture\n' "$orphan" >"$fixture/$exemptions_rel"
expect exemption accepté
printf '%s\t\n' "$orphan" >"$fixture/$exemptions_rel"
expect exemption-sans-raison exemption_without_reason
printf '%s\traison de fixture\n' "$orphan" >"$fixture/$exemptions_rel"
printf '%s\n' "$orphan" >"$fixture/$ci_list_rel"
expect exemption-inutile stale_exemption

# Une entrée de liste sans fichier est refusée.
reset_fixture
printf '%s\n' "$orphan" >"$fixture/$ci_list_rel"
printf 'tests/harness/absent-test.sh\n' >"$fixture/$list_rel"
expect entree-fantome missing_listed_test

count="$(find "$repo_root/tests/harness" "$repo_root/tests/agent-guard" -maxdepth 1 -type f -name '*-test.sh' | wc -l | tr -d ' ')"
echo "HARNESS_TEST_REGISTRATION=PASS tests=$count exempted=$(wc -l <"$tmp/real/exempted" | tr -d ' ')"
