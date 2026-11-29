#!/usr/bin/env bash
# PRD-97 : Music Assistant ne porte plus de patch local du fournisseur Jellyfin.
# Polyfin corrige CanDownload=false pour l'audio (moodiness/polyfin#1504, corrige en 0.89.2) ;
# le contournement livre par kube-ops#1977 (parsers.py du paquet jellyfin monte en subPath)
# n'a donc plus lieu d'etre. Ce contrat verrouille l'absence de contournement :
#   1. pas de dossier patches/ dans l'application ;
#   2. pas de ConfigMap ma-jellyfin-parsers-patch, ni de montage subPath sur
#      providers/jellyfin/parsers.py, ni d'annotation Reloader dans le rendu kustomize ;
#   3. plus de garde de fidelite du patch (elle cassait la CI a chaque bump d'image MA) ;
#   4. auto-test : deux fixtures qui reintroduiraient le contournement sont refusees.
# Fixtures dans mktemp ; rien n'est ecrit dans le depot ; aucun port fixe.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="$ROOT/k8s/applications/automation/music-assistant"

fail() { echo "FAIL: $*" >&2; exit 1; }

# Un contournement est present si l'application porte le dossier patches/ ou si son rendu
# kustomize expose la ConfigMap du patch ou le chemin monte du paquet jellyfin de MA.
patch_present() {
  local app="$1" rendered=""
  if [[ -e "$app/patches" ]]; then
    return 0
  fi
  if command -v kustomize >/dev/null 2>&1 && [[ -f "$app/kustomization.yaml" ]]; then
    rendered="$(kustomize build "$app" 2>/dev/null || true)"
    if grep -qF 'ma-jellyfin-parsers-patch' <<<"$rendered"; then
      return 0
    fi
    if grep -qF 'providers/jellyfin/parsers.py' <<<"$rendered"; then
      return 0
    fi
  fi
  return 1
}

# 1. L'application ne porte plus de contournement.
if patch_present "$APP"; then
  fail "l'application Music Assistant porte encore le patch local du fournisseur Jellyfin"
fi

# 2. Le rendu ne mentionne ni ConfigMap, ni montage subPath, ni Reloader du patch.
if command -v kustomize >/dev/null 2>&1; then
  out="$(kustomize build "$APP")"
  for needle in 'ma-jellyfin-parsers-patch' 'subPath: parsers.py' 'providers/jellyfin/parsers.py' 'configmap.reloader.stakater.com/reload'; do
    if grep -qF "$needle" <<<"$out"; then
      fail "le rendu porte encore le contournement Jellyfin : $needle"
    fi
  done
  # Le retrait du patch ne doit pas vider le Deployment de ses volumes utiles.
  grep -q 'name: music-assistant-data' <<<"$out" || fail "le volume de donnees a disparu"
  grep -q 'name: tmp' <<<"$out" || fail "le volume tmp a disparu"
  # Aucun montage ne touche plus le paquet installe de Music Assistant.
  if grep -qF 'mountPath: /app/' <<<"$out"; then
    fail "le Deployment monte encore un fichier du paquet installe de Music Assistant"
  fi
fi

# 3. La garde de fidelite du patch est retiree (elle forcait le rappel a chaque bump MA).
if [[ -e "$ROOT/tests/harness/ma-jellyfin-patch-test.sh" ]]; then
  fail "la garde tests/harness/ma-jellyfin-patch-test.sh doit etre retiree"
fi
if grep -q 'ma-jellyfin-patch-test.sh' "$ROOT/scripts/check-bash-tests.list"; then
  fail "scripts/check-bash-tests.list reference encore la garde du patch"
fi

# 4. Auto-test : le detecteur refuse deux fixtures qui reintroduiraient le contournement.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/app-patches/patches"
printf '%s\n' '# fixture' >"$work/app-patches/patches/jellyfin-parsers.py"
if ! patch_present "$work/app-patches"; then
  fail "auto-test : un dossier patches/ doit etre detecte comme contournement"
fi

mkdir -p "$work/app-render"
cat >"$work/app-render/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
configMapGenerator:
  - name: ma-jellyfin-parsers-patch
    files:
      - parsers.py=parsers.py
YAML
printf '%s\n' '# fixture' >"$work/app-render/parsers.py"
if command -v kustomize >/dev/null 2>&1; then
  if ! patch_present "$work/app-render"; then
    fail "auto-test : une ConfigMap ma-jellyfin-parsers-patch doit etre detectee comme contournement"
  fi
fi

echo "ma-no-local-patch-test: PASS"
