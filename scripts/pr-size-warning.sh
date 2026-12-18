#!/usr/bin/env bash
# Avertissement de taille de PR, NON BLOQUANT : sort toujours 0.
#
# Pourquoi : le merge automatique (pr-scope-check.sh --strict) refuse une PR de plus de
# 400 lignes modifiées ou 15 fichiers ; le plafond dur de la PR est 1500 lignes / 50 fichiers.
# Un agent qui ne connaît pas ces seuils les découvre à la revue, après coup. Ce script les lui
# montre à chaque commit (hook pre-commit, stage pre-commit et pre-push), sans rien bloquer.
#
# Usage : bash scripts/pr-size-warning.sh [base]   (défaut : merge-base avec origin/main)
# Variables : PR_SIZE_WARN_LINES (400), PR_SIZE_WARN_FILES (15), PR_SIZE_HARD_LINES (1500),
#             PR_SIZE_HARD_FILES (50).
set -uo pipefail

warn_lines=${PR_SIZE_WARN_LINES:-400}
warn_files=${PR_SIZE_WARN_FILES:-15}
hard_lines=${PR_SIZE_HARD_LINES:-1500}
hard_files=${PR_SIZE_HARD_FILES:-50}

base=${1:-}
if [ -z "$base" ]; then
  base=$(git merge-base HEAD origin/main 2>/dev/null || git rev-parse --verify -q HEAD~1 || true)
fi
[ -n "$base" ] || exit 0

read -r lines files < <(git diff --numstat "$base" 2>/dev/null |
  awk '{ if ($1 != "-") l += $1 + $2; else l += 0; f++ } END { print l + 0, f + 0 }')
lines=${lines:-0}
files=${files:-0}

if [ "$lines" -gt "$hard_lines" ] || [ "$files" -gt "$hard_files" ]; then
  echo "WARN taille de PR : $lines lignes, $files fichiers, AU-DESSUS du plafond dur ($hard_lines / $hard_files)." >&2
  echo "     La PR sera refusée. Découpe-la en PR plus petites (une PR = un changement cohérent)." >&2
elif [ "$lines" -gt "$warn_lines" ] || [ "$files" -gt "$warn_files" ]; then
  echo "WARN taille de PR : $lines lignes, $files fichiers, au-dessus de $warn_lines / $warn_files." >&2
  echo "     Le merge automatique refuse au-dessus de $warn_lines lignes ou $warn_files fichiers : la PR attendra un merge manuel." >&2
  echo "     Découpe-la si possible. Sinon ajoute une ligne « Taille justifiée : <raison> » à la description." >&2
else
  echo "taille de PR : $lines lignes, $files fichiers (seuil du merge automatique : $warn_lines / $warn_files)."
fi
exit 0
