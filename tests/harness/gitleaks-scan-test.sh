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

echo 'PASS: gitleaks-scan'
