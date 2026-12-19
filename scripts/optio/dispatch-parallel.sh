#!/usr/bin/env bash
# PLT-868 : exécution en parallèle des cas d'un test bash à cas.
#
# Un test bash à cas (tests/harness/optio-dispatch-test.sh) enchaîne des cas :
# chacun prépare son dossier de fixtures, joue le script sous test et vérifie
# le résultat. Jouer les 379 cas en série prend 7 min 11 s, plus que le budget
# d'un pod d'agent. Ce lanceur les joue en tranches parallèles, sans changer
# le verdict.
#
# Principe : le fichier source est recopié tel quel dans chaque tranche, avec
# un garde autour de chaque cas (« if optio_case_owned N ; then … fi »). Un cas
# n'est joué que par la tranche qui le possède. Ce qui n'est pas un cas
# (installation partagée, aides, queue) reste hors du garde : il est joué par
# toutes les tranches, dans le même ordre, donc les variables et les fonctions
# restent disponibles sans qu'une ligne ait à être déplacée.
#
# Les cas qui partagent un dossier de fixtures (une affectation `dir=` et les
# cas qui la reprennent) sont joués par la même tranche : ils dépendent les uns
# des autres.
#
# Le fichier source compte ses cas (cases=N). La somme des comptes des tranches
# doit valoir le nombre annoncé par le fichier (expected_case_count) : un cas
# perdu, joué deux fois ou une tranche morte fait échouer la porte.
#
# Usage : bash scripts/optio/dispatch-parallel.sh <fichier-source> [tranches]
# Lecture seule sur le dépôt : les tranches vivent dans un dossier temporaire.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail() {
  echo "OPTIO_PARALLEL=FAIL $*" >&2
  exit 1
}

src=${1:-}
[[ -n "$src" && -f "$src" ]] || fail "reason=missing_source path=${src:-empty}"

shards=${2:-${OPTIO_DISPATCH_SHARDS:-}}
if [[ -z "$shards" ]]; then
  shards="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
fi
if ! [[ "$shards" =~ ^[0-9]+$ ]] || (( shards < 1 )); then
  fail "reason=invalid_shard_count value=$shards"
fi
if (( shards > 8 )); then
  shards=8
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# --- analyse du fichier source ------------------------------------------------
#
# Contrat du fichier source :
#   - une affectation `dir=` à la colonne 0 prépare le dossier d'un cas ;
#   - `cases=$((cases + 1))` referme un cas, à n'importe quelle indentation
#     (un cas imbriqué dans une boucle) ;
#   - les définitions de fonctions sont à la colonne 0.
#
# Le contenu d'un here-document et le corps d'une fonction ne sont pas
# interprétés : ils sont recopiés tels quels.

declare -a lines=()
declare -a case_start=() case_end=() case_group=() case_weight=()
declare -a dir_prefix=()
nlines=0
case_count=0
group_count=0

# Les motifs de comptage des accolades sont dans des variables : une accolade
# littérale dans ${var//motif/} fermerait l'expansion.
open_pat='[^{]'
close_pat='[^}]'

hdr_re='^([[:space:]]*)(for|while|until|if|case)[[:space:]]'
close_re='^([[:space:]]*)(done|fi|esac)([[:space:]]|$)'

# skip_heredoc <index> : index de la première ligne après l'here-document
# commencé à <index>.
skip_heredoc() {
  local i=$1 line delimiter
  line=${lines[i]}
  [[ "$line" =~ \<\<-?[[:space:]]*[\'\"]?([A-Za-z_][A-Za-z0-9_]*) ]] ||
    { printf '%s\n' "$i"; return 0; }
  delimiter=${BASH_REMATCH[1]}
  i=$((i + 1))
  while (( i < nlines )); do
    line=${lines[i]}
    i=$((i + 1))
    if [[ "$line" == "$delimiter" ]]; then
      break
    fi
  done
  printf '%s\n' "$i"
}

# skip_function <index> : index de la première ligne après la fonction définie
# à <index>.
skip_function() {
  local i=$1 line depth=0 rest opens closes
  while (( i < nlines )); do
    line=${lines[i]}
    rest=${line//$open_pat/}; opens=${#rest}
    rest=${line//$close_pat/}; closes=${#rest}
    depth=$((depth + opens - closes))
    i=$((i + 1))
    if (( depth <= 0 )); then
      break
    fi
  done
  printf '%s\n' "$i"
}

# closer_after <index> <limite> <indent> : première ligne de fermeture de bloc
# (done, fi, esac) moins indentée que l'incrément qui précède. La fin d'un cas
# imbriqué est la fin du bloc qui le contient : le garde ne coupe jamais un
# bloc au milieu.
closer_after() {
  local i=$1 limit=$2 max_indent=$3 line
  while (( i < limit )); do
    line=${lines[i]}
    if [[ "$line" =~ $close_re ]]; then
      if (( ${#BASH_REMATCH[1]} < max_indent )); then
        printf '%s\n' "$i"
        return 0
      fi
    fi
    i=$((i + 1))
  done
  printf '%s\n' "-1"
}

# block_header_before <index> <indent> : en-tête du bloc qui contient
# <index> : la ligne la plus proche avant <index> qui ouvre un bloc encore
# ouvert et moins indenté que <indent>. Les fermetures rencontrées en
# remontant ferment les blocs qu'elles terminent : leurs en-têtes ne peuvent
# plus convenir.
block_header_before() {
  local i=$1 max_indent=$2 line limit=999999 indent
  while (( i > 0 )); do
    i=$((i - 1))
    line=${lines[i]}
    if [[ "$line" =~ $close_re ]]; then
      indent=${#BASH_REMATCH[1]}
      if (( indent < limit )); then
        limit=$indent
      fi
      continue
    fi
    if [[ "$line" =~ $hdr_re ]]; then
      indent=${#BASH_REMATCH[1]}
      if (( indent < limit && indent < max_indent )); then
        printf '%s\n' "$i"
        return 0
      fi
    fi
  done
  printf '%s\n' "-1"
}

parse_source() {
  local i=0 line trimmed indent cur n rest
  local region_start=0 region_dir=-1 region_weight=0
  local dir_count=0
  mapfile -t lines <"$src"
  nlines=${#lines[@]}
  dir_prefix=()
  case_count=0
  while (( i < nlines )); do
    dir_prefix[i]=$dir_count
    line=${lines[i]}
    if [[ "$line" == *"<<"* && "$line" != *"<<<"* ]] &&
      [[ "$line" =~ \<\<-?[[:space:]]*[\'\"]?([A-Za-z_][A-Za-z0-9_]*) ]]; then
      i=$(skip_heredoc "$i")
      dir_prefix[i]=$dir_count
      continue
    fi
    if [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*\(\)\ \{ ]]; then
      i=$(skip_function "$i")
      dir_prefix[i]=$dir_count
      continue
    fi
    trimmed="${line#"${line%%[![:space:]]*}"}"
    if [[ "$line" == dir=* ]]; then
      # Un dossier de fixtures : les cas qui le partagent forment un groupe,
      # joué par une seule tranche.
      dir_count=$((dir_count + 1))
      dir_prefix[i]=$dir_count
      region_dir=$i
    elif [[ "$trimmed" == 'cases=$((cases + 1))' ]]; then
      indent=$(( ${#line} - ${#trimmed} ))
      cur=$((case_count + 1))
      case_count=$cur
      if (( indent > 0 )); then
        # Un cas imbriqué dans une boucle : le garde entoure la boucle
        # entière, l'incrément compris.
        case_start[cur]=$(block_header_before "$i" "$indent")
        case_end[cur]=$(closer_after "$i" "$nlines" "$indent")
      else
        if (( region_dir >= 0 )); then
          case_start[cur]=$region_dir
        else
          # Un cas sans dossier : il reprend celui du cas précédent.
          case_start[cur]=$region_start
        fi
        case_end[cur]=$i
      fi
      if (( case_start[cur] < 0 )); then
        case_start[cur]=$i
      fi
      if (( case_end[cur] < 0 )); then
        case_end[cur]=$i
      fi
      if (( case_start[cur] > case_end[cur] )); then
        fail "reason=case_range_invalid case=$cur start=${case_start[cur]} end=${case_end[cur]}"
      fi
      case_group[cur]=${dir_prefix[case_start[cur]]}
      if (( case_group[cur] < 1 )); then
        fail "reason=no_case_group case=$cur start=${case_start[cur]}"
      fi
      case_weight[cur]=$region_weight
      region_weight=0
      region_start=$((case_end[cur] + 1))
      # Un cas imbriqué : les fermetures du bloc qui le contient appartiennent
      # au bloc, pas au cas suivant.
      while (( region_start < nlines )) && [[ "${lines[region_start]}" =~ $close_re ]] &&
        (( ${#BASH_REMATCH[1]} < indent )); do
        region_start=$((region_start + 1))
      done
      region_dir=-1
    fi
    # Le poids d'un cas compte ses appels au script sous test : c'est le
    # meilleur estimateur de sa durée, il sert à répartir les tranches.
    if [[ "$line" == *run_dispatch* ]]; then
      n=0
      rest=$line
      while [[ "$rest" == *run_dispatch* ]]; do
        n=$((n + 1))
        rest=${rest#*run_dispatch}
      done
      region_weight=$((region_weight + n))
    fi
    i=$((i + 1))
  done
  group_count=$dir_count
  (( case_count > 0 )) || fail "reason=no_case_found file=$src"
  (( group_count > 0 )) || fail "reason=no_case_group file=$src"
}

# --- répartition des cas ------------------------------------------------------

# Chaque groupe de cas appartient à une tranche. Les groupes les plus lourds
# (le plus d'appels au script sous test) sont placés en premier, sur la tranche
# la moins chargée : un groupe lent est joué seul, les groupes légers se
# partagent.
declare -a group_weight=() order=("") loads=() owns=()

assign_groups() {
  local c g a b swap best s
  group_weight=()
  for (( c = 1; c <= case_count; c++ )); do
    g=${case_group[c]}
    group_weight[g]=$(( ${group_weight[g]:-0} + case_weight[c] ))
  done
  order=("")
  for (( g = 1; g <= group_count; g++ )); do
    order+=("$g")
  done
  for (( a = 1; a <= group_count; a++ )); do
    for (( b = a + 1; b <= group_count; b++ )); do
      if (( ${group_weight[${order[b]}]:-0} > ${group_weight[${order[a]}]:-0} )); then
        swap=${order[a]}
        order[a]=${order[b]}
        order[b]=$swap
      fi
    done
  done
  loads=()
  owns=()
  for (( s = 0; s < shards; s++ )); do
    loads[s]=0
    owns[s]=""
  done
  for g in "${order[@]:1}"; do
    best=0
    for (( s = 1; s < shards; s++ )); do
      if (( loads[s] < loads[best] )); then
        best=$s
      fi
    done
    loads[best]=$((loads[best] + group_weight[g]))
    owns[best]="${owns[best]} $g"
  done
}

# --- tranches -----------------------------------------------------------------

# Une tranche est le fichier source, avec un garde autour de chaque cas et la
# liste des groupes qu'elle possède. Le reste du fichier est identique dans
# toutes les tranches : même installation, mêmes aides, même ordre.
write_shard() {
  local s=$1 i=0 line c top
  local -A starts=()
  local stack=()
  for (( c = 1; c <= case_count; c++ )); do
    starts[${case_start[c]}]="${starts[${case_start[c]}]:-} $c"
  done
  {
    while IFS= read -r line; do
      for c in ${starts[$i]:-}; do
        printf 'if optio_case_owned %d; then\n' "${case_group[c]}"
        stack+=("$c")
      done
      printf '%s\n' "$line"
      while (( ${#stack[@]} > 0 )); do
        top=${stack[${#stack[@]} - 1]}
        if (( case_end[$top] < i )); then
          fail "reason=case_range_overlap case=$top start=${case_start[top]} end=${case_end[top]}"
        fi
        if (( case_end[$top] != i )); then
          break
        fi
        printf 'fi\n'
        unset 'stack[${#stack[@]} - 1]'
      done
      i=$((i + 1))
    done <"$src"
  } >"$work/body-$s.sh"
  (( ${#stack[@]} == 0 )) || fail "reason=case_not_closed shard=$s"
  {
    head -n 1 "$work/body-$s.sh"
    printf '%s\n' \
      "# PLT-868 : tranche $s sur $shards, générée par scripts/optio/dispatch-parallel.sh." \
      "OPTIO_DISPATCH_OWNED=\" ${owns[s]} \"" \
      "optio_case_owned() {" \
      "  case \" \$OPTIO_DISPATCH_OWNED \" in" \
      "    *\" \$1 \"*) return 0 ;;" \
      "    *) return 1 ;;" \
      "  esac" \
      "}" \
      "OPTIO_DISPATCH_SHARD=$s" \
      "OPTIO_DISPATCH_SHARDS=$shards"
    tail -n +2 "$work/body-$s.sh"
  } >"$work/shard-$s.sh"
}

parse_source
assign_groups

for (( s = 0; s < shards; s++ )); do
  write_shard "$s"
done

# --- exécution ----------------------------------------------------------------

pids=()
for (( s = 0; s < shards; s++ )); do
  (
    OPTIO_DISPATCH_SHARD=$s \
      OPTIO_DISPATCH_SHARDS=$shards \
      OPTIO_DISPATCH_REPO_ROOT="$repo_root" \
      bash "$work/shard-$s.sh" >"$work/out-$s" 2>"$work/err-$s"
  ) &
  pids+=("$!")
done

failed=0
for (( s = 0; s < shards; s++ )); do
  if ! wait "${pids[s]}"; then
    failed=1
    echo "OPTIO_PARALLEL=FAIL reason=shard_failed shard=$s" >&2
    sed -n '1,40p' "$work/err-$s" >&2 || true
  fi
done
(( failed == 0 )) || exit 1

played=0
for (( s = 0; s < shards; s++ )); do
  count="$(sed -n 's/.*cases=\([0-9][0-9]*\).*/\1/p' "$work/out-$s" | tail -n 1)"
  [[ -n "$count" ]] || count=0
  played=$((played + count))
done

expected="$(sed -n 's/^expected_case_count=\([0-9][0-9]*\)$/\1/p' "$src" | tail -n 1)"
if [[ -n "$expected" && "$played" != "$expected" ]]; then
  fail "reason=case_count_mismatch expected=$expected got=$played"
fi

echo "OPTIO_PARALLEL=PASS shards=$shards cases=$played"
