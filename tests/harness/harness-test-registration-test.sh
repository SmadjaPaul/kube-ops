#!/usr/bin/env bash
# PLT-627 : porte d'inscription des tests de tests/harness/.
#
# Un test que rien n'appelle n'est jamais joue : il ne prouve rien et donne une
# fausse impression de couverture. Ce test refuse tout tests/harness/*-test.sh
# qui n'est inscrit par aucun point d'entree du depot.
#
# Inscriptions acceptees :
#   - scripts/check-bash-tests.list : tests bash joues par `mise run check` (check:local) ;
#   - package.json : sous-checks npm joues par `npm run check` (CI) ;
#   - un script du depot (scripts/, tests/, .justfile, mise.toml) ;
#   - un workflow de la CI (.github/) ;
#   - scripts/check-bash-tests.exemptions.tsv : exemption, raison obligatoire.
#
# Un test qui ne se cite que dans son propre fichier (assertion
# d'auto-inscription) n'est pas inscrit : sa propre mention est ignoree.
#
# Statique : aucun reseau, aucune ecriture dans le depot, aucun port fixe. Les
# fixtures negatives (test non inscrit, inscription acceptee, exemption sans
# raison) sont baties dans un bac a sable `mktemp`.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
guard_rel="tests/harness/$(basename "${BASH_SOURCE[0]}")"
list_rel="scripts/check-bash-tests.list"
exemptions_rel="scripts/check-bash-tests.exemptions.tsv"
harness_rel="tests/harness"
marker="@@KUBE_OPS_SOURCE@@"

fail() {
  echo "HARNESS_TEST_REGISTRATION=FAIL $*" >&2
  exit 1
}

# Le corpus sert a rechercher des appels source, pas a indexer les artefacts
# binaires d'un worktree. Grep en locale C ignore les fichiers avec NUL; exclure
# explicitement le bytecode Python, qui peut aussi provoquer un echec multibyte
# dans awk selon la locale du runner.
is_text_source() {
  local file="$1"
  case "$file" in
    *.pyc|*/__pycache__/*) return 1 ;;
  esac
  LC_ALL=C grep -Iq . "$file"
}

# build_corpus <racine> <sortie> : ecrit le contenu de chaque fichier capable
# d'appeler un test, precede de son chemin relatif. La table d'exemptions et ce
# test lui-meme sont exclus : leurs mentions ne valident pas une inscription.
build_corpus() {
  local root="$1" out="$2" dir file rel
  : >"$out"
  for rel in package.json .justfile mise.toml; do
    if [[ -f "$root/$rel" ]]; then
      {
        printf '%s%s\n' "$marker" "$rel"
        cat "$root/$rel"
        printf '\n'
      } >>"$out"
    fi
  done
  for dir in scripts tests .github; do
    if [[ ! -d "$root/$dir" ]]; then continue; fi
    while IFS= read -r file; do
      rel="${file#"$root"/}"
      case "$rel" in
        "$exemptions_rel"|"$guard_rel") continue ;;
      esac
      if ! is_text_source "$file"; then continue; fi
      {
        printf '%s%s\n' "$marker" "$rel"
        cat "$file" 2>/dev/null || true
        # Un fichier sans retour a la ligne finale ne doit pas coller le
        # marqueur du fichier suivant a sa derniere ligne.
        printf '\n'
      } >>"$out"
    done < <(find "$root/$dir" -type f | sort)
  done
}

# mentions <corpus> : ecrit "<chemin du test><TAB><fichier source>" pour chaque
# mention d'un test de tests/harness/ trouvee dans le corpus.
mentions() {
  awk -v marker="$marker" '
    index($0, marker) == 1 { file = substr($0, length(marker) + 1); next }
    {
      rest = $0
      while (match(rest, /tests\/harness\/[[:alnum:]._-]+-test\.sh/)) {
        print substr(rest, RSTART, RLENGTH) "\t" file
        rest = substr(rest, RSTART + RLENGTH)
      }
    }
  ' "$1" | sort -u
}

# parse_exemptions <fichier> : ecrit "<chemin><TAB><raison>" par exemption
# valide. Une ligne sans chemin ou sans raison est refusee (code 1) : une
# exemption sans raison n'est pas une exemption.
parse_exemptions() {
  local file="$1" line path reason
  if [[ ! -f "$file" ]]; then return 0; fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ -z "${line//[[:space:]]/}" || "${line:0:1}" == "#" ]]; then continue; fi
    if [[ "$line" != *$'\t'* ]]; then
      echo "malformed_exemption line=$line" >&2
      return 1
    fi
    path="${line%%$'\t'*}"
    reason="${line#*$'\t'}"
    if [[ -z "${path//[[:space:]]/}" || -z "${reason//[[:space:]]/}" ]]; then
      echo "malformed_exemption line=$line" >&2
      return 1
    fi
    printf '%s\t%s\n' "$path" "$reason"
  done <"$file"
}

# is_registered <mentions> <chemin> : vrai si un fichier source autre que le
# test lui-meme cite ce test (la liste, package.json, un script ou la CI).
is_registered() {
  awk -F'\t' -v path="$2" '$1 == path && $2 != path { found = 1 } END { exit(found ? 0 : 1) }' "$1"
}

# is_exempted <exemptions> <chemin> : vrai si le test est dans la table des
# exemptions.
is_exempted() {
  awk -F'\t' -v path="$2" '$1 == path { found = 1 } END { exit(found ? 0 : 1) }' "$1"
}

# check_root <racine> <repertoire de travail> : controle l'inscription des tests
# de tests/harness/ d'une racine donnee. Ecrit un motif par probleme et rend 1
# si la porte refuse.
check_root() {
  local root="$1" work="$2"
  local corpus="$work/corpus" mentions_file="$work/mentions" exemptions="$work/exemptions"
  local problems=0 path reason file listed

  mkdir -p "$work"
  build_corpus "$root" "$corpus"
  mentions "$corpus" >"$mentions_file"
  if ! parse_exemptions "$root/$exemptions_rel" >"$exemptions"; then
    echo "reason=malformed_exemptions file=$exemptions_rel"
    problems=$((problems + 1))
  fi

  # 1. Une exemption existe, porte une raison et reste necessaire.
  while IFS=$'\t' read -r path reason; do
    if [[ -z "$path" ]]; then continue; fi
    if [[ ! -f "$root/$path" ]]; then
      echo "reason=stale_exemption path=$path detail=missing_file"
      problems=$((problems + 1))
      continue
    fi
    case "$path" in
      "$harness_rel"/*) ;;
      *)
        echo "reason=out_of_scope_exemption path=$path"
        problems=$((problems + 1))
        continue
        ;;
    esac
    if is_registered "$mentions_file" "$path"; then
      echo "reason=stale_exemption path=$path detail=registered"
      problems=$((problems + 1))
    fi
  done <"$exemptions"

  # 2. Chaque test de tests/harness/ est inscrit ou exempte.
  while IFS= read -r file; do
    path="$harness_rel/$(basename "$file")"
    if is_registered "$mentions_file" "$path"; then continue; fi
    if is_exempted "$exemptions" "$path"; then continue; fi
    echo "reason=orphan_test path=$path"
    problems=$((problems + 1))
  done < <(find "$root/$harness_rel" -maxdepth 1 -type f -name '*-test.sh' 2>/dev/null | sort)

  # 3. Chaque entree de la liste des tests bash existe (une entree fantome ne
  # serait jamais jouee).
  if [[ -f "$root/$list_rel" ]]; then
    while IFS= read -r listed; do
      if [[ -z "$listed" ]]; then continue; fi
      if [[ ! -f "$root/$listed" ]]; then
        echo "reason=missing_listed_test path=$listed"
        problems=$((problems + 1))
      fi
    done < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$root/$list_rel" | grep -v '^$')
  fi

  return $((problems > 0 ? 1 : 0))
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/harness-test-registration.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# --- le depot reel ---------------------------------------------------------------
if ! problems="$(check_root "$repo_root" "$tmp/real")"; then
  fail "$(printf '%s' "$problems" | tr '\n' ' ')"
fi

# --- fixtures negatives ----------------------------------------------------------
fixture="$tmp/fixture"
mkdir -p "$fixture/tests/harness" "$fixture/scripts"
printf '#!/usr/bin/env bash\n# fixture\n' >"$fixture/tests/harness/fixture-orphan-test.sh"
: >"$fixture/scripts/check-bash-tests.list"
: >"$fixture/scripts/check-bash-tests.exemptions.tsv"
printf '{"scripts":{}}\n' >"$fixture/package.json"
mkdir -p "$fixture/scripts/__pycache__"
printf 'tests/harness/fixture-orphan-test.sh\000\377\200' >"$fixture/scripts/__pycache__/fixture.cpython-315.pyc"
printf 'tests/harness/fixture-orphan-test.sh\000binary\n' >"$fixture/scripts/fixture-binary.dat"

# Un test que rien n'appelle est refuse.
if out="$(check_root "$fixture" "$tmp/fixture-unregistered" 2>&1)"; then
  fail "reason=fixture_orphan_not_detected"
fi
if ! grep -q 'reason=orphan_test path=tests/harness/fixture-orphan-test.sh' <<<"$out"; then
  fail "reason=fixture_orphan_message_missing out=$out"
fi

# Le meme test inscrit dans la liste des tests bash n'est plus orphelin.
printf 'tests/harness/fixture-orphan-test.sh\n' >"$fixture/scripts/check-bash-tests.list"
if ! out="$(check_root "$fixture" "$tmp/fixture-listed" 2>&1)"; then
  fail "reason=fixture_registered_rejected out=$out"
fi

# Une exemption sans raison est refusee.
: >"$fixture/scripts/check-bash-tests.list"
printf 'tests/harness/fixture-orphan-test.sh\t\n' >"$fixture/scripts/check-bash-tests.exemptions.tsv"
if out="$(check_root "$fixture" "$tmp/fixture-empty-reason" 2>&1)"; then
  fail "reason=fixture_exemption_without_reason_accepted"
fi
if ! grep -q 'reason=malformed_exemptions' <<<"$out"; then
  fail "reason=fixture_exemption_message_missing out=$out"
fi

# Une exemption justifiee est acceptee.
printf 'tests/harness/fixture-orphan-test.sh\traison de fixture\n' >"$fixture/scripts/check-bash-tests.exemptions.tsv"
if ! out="$(check_root "$fixture" "$tmp/fixture-justified" 2>&1)"; then
  fail "reason=fixture_justified_exemption_rejected out=$out"
fi

# Une exemption devenue inutile (test inscrit) est refusee.
printf 'tests/harness/fixture-orphan-test.sh\traison de fixture\n' >"$fixture/scripts/check-bash-tests.exemptions.tsv"
printf 'tests/harness/fixture-orphan-test.sh\n' >"$fixture/scripts/check-bash-tests.list"
if out="$(check_root "$fixture" "$tmp/fixture-stale" 2>&1)"; then
  fail "reason=fixture_stale_exemption_accepted"
fi
if ! grep -q 'reason=stale_exemption path=tests/harness/fixture-orphan-test.sh' <<<"$out"; then
  fail "reason=fixture_stale_exemption_message_missing out=$out"
fi

count="$(find "$repo_root/$harness_rel" -maxdepth 1 -type f -name '*-test.sh' | wc -l | tr -d ' ')"
echo "HARNESS_TEST_REGISTRATION=PASS tests=$count"
