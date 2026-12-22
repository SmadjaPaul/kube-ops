#!/usr/bin/env bash
# PLT-1044 : aucun test n'envoie une variable à `grep -q` par un tuyau. `grep -q` peut fermer le tuyau avant la fin de
# `printf` ; sous pipefail, le test échoue alors au hasard. Forme attendue : grep -q motif <<<"$variable".
# Hors contrôle : la sortie d'une commande envoyée à `grep -q`.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Fichiers en faute parmi les arguments, un par ligne ; `echo` ou `printf` d'une variable, sur une ou plusieurs lignes.
offenders() {
  perl -0777 -ne 'print "$ARGV\n" if /^[^#\n]*\b(?:printf\s+(["\x27])%s(?:\\n)?\1|echo)\s+"?\$\{?\w+\}?"?\s*(?:\\\n\s*)?\|\s*(?:\\\n\s*)?grep\s+(?:-[\w-]+\s+)*-(?:\w*q|-quiet)/m' "$@"
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pipe='|'
printf 'printf "%%s\\n" "$x" %s grep -qF a\n' "$pipe" >"$work/1"
printf 'printf %s "$x" %s\n  grep -F -q a\n' "'%s'" "$pipe" >"$work/2"
printf 'if echo $x %s grep -Eq a; then :; fi\n' "$pipe" >"$work/3"
printf 'grep -q a <<<"$x"\nprintf "%%s" "$x" %s grep -c a\n# echo "$x" %s grep -q a\n' "$pipe" "$pipe" >"$work/ok"
[ "$(offenders "$work"/*)" = "$(printf '%s\n' "$work/1" "$work/2" "$work/3")" ] || { echo "GREP_Q_PIPE=FAIL reason=self_test"; exit 1; }

mapfile -t files < <(git ls-files 'tests/*.sh')
[ "${#files[@]}" -gt 100 ] || { echo "GREP_Q_PIPE=FAIL reason=files_missing"; exit 1; }
bad=$(offenders "${files[@]}")
[ -z "$bad" ] || { printf 'GREP_Q_PIPE=FAIL forme attendue : grep -q motif <<<"$variable"\n%s\n' "$bad"; exit 1; }
echo "GREP_Q_PIPE=PASS files=${#files[@]}"
