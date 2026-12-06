#!/usr/bin/env bash
# PLT-596 : le hook gitleaks passe sur un contenu sain et échoue sur un faux jeton.
# Le faux jeton est assemblé à l'exécution : aucun jeton, même factice, n'est commité.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git -C "$work" init -q
cp "$root/.gitleaks.toml" "$work/"
printf 'replicas: 1\n' >"$work/values.yaml"
git -C "$work" add -A

scan() { (cd "$work" && bash "$root/scripts/gitleaks-scan.sh") >"$work.log" 2>&1; }
trap 'rm -rf "$work" "$work.log"' EXIT

scan || { cat "$work.log" >&2; echo 'FAIL: contenu sain refusé' >&2; exit 1; }

# Forme d'un jeton GitHub (préfixe + 36 caractères), valeur inventée et non valide.
fake="ghp_$(printf '%s' 'Zk3Qm9Xv2Lp7Rt5Wc8Nd' '1Hs6By4Gf0Ja9Ue3')"
printf 'github_token: %s\n' "$fake" >"$work/leak.yaml"
git -C "$work" add -A

rc=0
scan || rc=$?
[ "$rc" = 1 ] || { cat "$work.log" >&2; echo "FAIL: faux jeton non détecté (code $rc)" >&2; exit 1; }
grep -q 'leaks found: 1' "$work.log" || { cat "$work.log" >&2; echo 'FAIL: échec sans détection' >&2; exit 1; }
if grep -qF "$fake" "$work.log"; then echo 'FAIL: valeur non masquée dans le journal' >&2; exit 1; fi

# Une exception ne vaut que pour son fichier : la même ligne ailleurs est refusée.
rm "$work/leak.yaml"
printf 'export APP_OTHER_SECRET=%s\n' "$fake" >"$work/other.sh"
git -C "$work" add -A
if scan; then echo 'FAIL: exception appliquée hors de son fichier' >&2; exit 1; fi

# PLT-420c : le binaire est résolu par `mise which` avant le cd dans le répertoire temporaire.
# Le shim gitleaks du PATH échoue (mise non approuvé dans le tmp) ; le vrai binaire, lui, passe.
stubs="$(mktemp -d)"
trap 'rm -rf "$work" "$work.log" "$stubs"' EXIT
mkdir "$stubs/shim" "$stubs/real" "$stubs/nomise"
printf '#!/bin/sh\necho "mise: config non approuvée" >&2\nexit 99\n' >"$stubs/shim/gitleaks"
printf '#!/bin/sh\necho REAL-GITLEAKS-RAN\nexit 0\n' >"$stubs/real/gitleaks"
# shellcheck disable=SC2016  # le $1 est celui du stub
printf '#!/bin/sh\n[ "$1 $2" = "which gitleaks" ] && echo "%s/real/gitleaks"\n' "$stubs" >"$stubs/shim/mise"
chmod +x "$stubs"/shim/* "$stubs"/real/*
git -C "$work" rm -q -f --cached leak.yaml other.sh 2>/dev/null || true
rm -f "$work/other.sh" "$work/leak.yaml"
git -C "$work" add -A

out="$(cd "$work" && PATH="$stubs/shim:/usr/bin:/bin" bash "$root/scripts/gitleaks-scan.sh" 2>&1)" \
  || { echo "$out" >&2; echo 'FAIL: binaire non résolu via mise which' >&2; exit 1; }
grep -q REAL-GITLEAKS-RAN <<<"$out" || { echo 'FAIL: le vrai binaire n a pas tourné' >&2; exit 1; }

# Introuvable (ni mise, ni PATH) : échec explicite, code 2, jamais un faux PASS.
rc=0
out="$(cd "$work" && PATH="$stubs/nomise:/usr/bin:/bin" bash "$root/scripts/gitleaks-scan.sh" 2>&1)" || rc=$?
[ "$rc" = 2 ] || { echo "FAIL: gitleaks absent doit donner 2 (code $rc)" >&2; exit 1; }
grep -q 'GITLEAKS=BLOCKED' <<<"$out" || { echo 'FAIL: message BLOCKED absent' >&2; exit 1; }

# mise présent mais `which` échoue et gitleaks absent du PATH : échec explicite.
printf '#!/bin/sh\nexit 1\n' >"$stubs/nomise/mise"; chmod +x "$stubs/nomise/mise"
rc=0
(cd "$work" && PATH="$stubs/nomise:/usr/bin:/bin" bash "$root/scripts/gitleaks-scan.sh") >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] || { echo "FAIL: mise which en échec doit donner 2 (code $rc)" >&2; exit 1; }

echo 'PASS: gitleaks-scan'
