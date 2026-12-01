#!/usr/bin/env bash
# PLT-658 : le jeton de tache Optio (.optio-run-token) reste hors du depot.
#
# Le pod Optio ecrit `.optio-run-token` dans la copie de travail du depot : c'est
# le jeton de la tache (PLT-648 ; refus 401 constate le 29/11 sur l'API Optio).
# Ce fichier est un secret, donc :
#   - `.gitignore` doit l'ignorer : `git check-ignore .optio-run-token` reussit ;
#   - git ne doit jamais le suivre ;
#   - la consigne de tache (docs/operations/optio-intake.md, consigne CODE lue
#     par scripts/optio/dispatch.sh) doit en interdire la lecture et l'usage.
#
# Le test echoue des que l'entree disparait du `.gitignore` ou que la consigne
# cesse d'interdire ce fichier. Les cas negatifs (copies cassees) sont refuses :
# un test qui accepte une copie cassee ne prouve rien.
#
# Statique : aucun acces cluster, aucun secret lu, aucune ecriture dans le depot
# (les fixtures sont baties dans un mktemp).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
token_file=".optio-run-token"
intake_rel="docs/operations/optio-intake.md"

fail() {
  echo "OPTIO_RUN_TOKEN_IGNORE=FAIL $*" >&2
  exit 1
}

# Motif de l'interdiction : la meme ligne nomme le fichier du jeton et en
# interdit la lecture ou l'usage.
prohibition_pattern='\.optio-run-token.*(interdit|interdits|interdire|ne l.affiche|ne l.utilise|n.affiche|n.utilise)'

# check_ignored <racine> : git ignore le fichier du jeton et ne le suit pas.
check_ignored() {
  local root="$1"
  if ! (cd "$root" && git check-ignore -q --no-index "$token_file" >/dev/null 2>&1); then
    return 1
  fi
  if (cd "$root" && git ls-files --error-unmatch -- "$token_file" >/dev/null 2>&1); then
    return 1
  fi
  return 0
}

# consigne_block <fichier> : le bloc de consigne de tache (CODE) du document
# d'intake, celui que scripts/optio/dispatch.sh recopie mot pour mot.
consigne_block() {
  awk '
    /^```text[[:space:]]*$/ { in_block = 1; buf = ""; next }
    in_block && /^```[[:space:]]*$/ {
      if (buf ~ /Livre une seule PR dont le titre finit par/) { printf "%s", buf; exit }
      in_block = 0
      next
    }
    in_block { buf = buf $0 "\n" }
  ' "$1"
}

# check_consigne <fichier> : la consigne de tache interdit la lecture et
# l'usage du fichier du jeton.
check_consigne() {
  local block
  block="$(consigne_block "$1")"
  [[ -n "$block" ]] || return 1
  grep -qEi "$prohibition_pattern" <<<"$block" || return 1
  return 0
}

[[ -f "$repo_root/$intake_rel" ]] || fail "reason=missing_intake_doc path=$intake_rel"

# --- le depot reel -----------------------------------------------------------------
if ! check_ignored "$repo_root"; then
  rule="$(cd "$repo_root" && git check-ignore -v --no-index "$token_file" 2>&1 || true)"
  fail "reason=token_not_ignored file=$token_file rule=$rule"
fi

if ! check_consigne "$repo_root/$intake_rel"; then
  fail "reason=consigne_does_not_forbid_the_token path=$intake_rel"
fi

# --- cas negatifs : chaque copie cassee doit etre refusee --------------------------
work="$(mktemp -d "${TMPDIR:-/tmp}/optio-run-token-ignore.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Un depot dont le `.gitignore` ne porte pas l'entree : le fichier du jeton n'est
# plus ignore, la garantie a disparu.
fixture="$work/without-entry"
git init -q -b main "$fixture"
printf 'node_modules/\n' >"$fixture/.gitignore"
if check_ignored "$fixture"; then
  fail "reason=fixture_without_gitignore_entry_accepted"
fi

# Le meme depot avec l'entree : la garantie est presente.
printf '%s\n' "$token_file" >>"$fixture/.gitignore"
if ! check_ignored "$fixture"; then
  fail "reason=fixture_with_gitignore_entry_rejected"
fi

# Un jeton suivi par git : le secret est dans l'historique, la garantie est rompue.
printf 'jeton\n' >"$fixture/$token_file"
(cd "$fixture" && git add -f "$token_file" &&
  git -c user.email=t@t -c user.name=t commit -qm "jeton") >/dev/null 2>&1
if check_ignored "$fixture"; then
  fail "reason=fixture_tracked_token_accepted"
fi

# Une consigne qui ne cite pas le fichier du jeton : rien n'est interdit.
fixture_doc="$work/intake-without-rule.md"
cat >"$fixture_doc" <<'EOF'
# Consigne

```text
Tu es l'orchestrateur des tickets confies a Optio.

Livre une seule PR dont le titre finit par (IDENTIFIANT). Ne merge pas. N'ajoute aucun secret.
```
EOF
if check_consigne "$fixture_doc"; then
  fail "reason=fixture_consigne_without_rule_accepted"
fi

# Une consigne qui cite le fichier sans en interdire l'usage : nommer n'est pas
# proteger.
fixture_doc="$work/intake-without-prohibition.md"
cat >"$fixture_doc" <<'EOF'
# Consigne

```text
Tu es l'orchestrateur des tickets confies a Optio.

Livre une seule PR dont le titre finit par (IDENTIFIANT). Le fichier `.optio-run-token` est le jeton de la tache.
```
EOF
if check_consigne "$fixture_doc"; then
  fail "reason=fixture_consigne_without_prohibition_accepted"
fi

echo "OPTIO_RUN_TOKEN_IGNORE=PASS"
