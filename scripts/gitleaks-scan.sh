#!/usr/bin/env bash
# PLT-596 : scan de fuites du hook pre-commit `gitleaks`.
# Lit l'index Git (ce qui sera commité), donc `prek run --all-files` et un commit
# scannent le même contenu. L'historique n'est pas lu. Les faux positifs connus
# sont dans .gitleaks.toml. Sans gitleaks, échec : un contrôle sauté ne vaut pas PASS.
set -euo pipefail

command -v gitleaks >/dev/null || {
  echo 'GITLEAKS=BLOCKED (gitleaks absent : mise install --locked)' >&2
  exit 2
}

snapshot="$(mktemp -d)"
trap 'rm -rf "$snapshot"' EXIT
git checkout-index --all --prefix="$snapshot/"
cd "$snapshot"
gitleaks dir --redact --no-banner --config .gitleaks.toml .
