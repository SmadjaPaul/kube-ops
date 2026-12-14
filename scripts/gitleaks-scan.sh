#!/usr/bin/env bash
# PLT-596 : scan de fuites du hook pre-commit `gitleaks`.
# Lit l'index Git (ce qui sera commité), donc `prek run --all-files` et un commit
# scannent le même contenu. L'historique n'est pas lu. Les faux positifs connus
# sont dans .gitleaks.toml. Sans gitleaks, échec : un contrôle sauté ne vaut pas PASS.
set -euo pipefail

# Le binaire est résolu ici, depuis la racine du dépôt (config mise approuvée), avant le
# `cd` dans le répertoire temporaire : le shim mise y refuserait de s'exécuter (config non
# approuvée) et on n'élargit pas les chemins de confiance. Repli sur le PATH hors mise.
gitleaks_bin=""
if command -v mise >/dev/null 2>&1; then
  gitleaks_bin="$(mise which gitleaks 2>/dev/null || true)"
fi
[ -n "$gitleaks_bin" ] || gitleaks_bin="$(command -v gitleaks 2>/dev/null || true)"
[ -n "$gitleaks_bin" ] && [ -x "$gitleaks_bin" ] || {
  echo 'GITLEAKS=BLOCKED (gitleaks absent : mise install --locked)' >&2
  exit 2
}

snapshot="$(mktemp -d)"
trap 'rm -rf "$snapshot"' EXIT
git checkout-index --all --prefix="$snapshot/"
cd "$snapshot"
"$gitleaks_bin" dir --redact --no-banner --config .gitleaks.toml .
