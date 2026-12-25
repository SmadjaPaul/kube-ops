#!/usr/bin/env bash
# PLT-925 : outils du pod d'agent Optio, depuis dev-toolchain (meme source que le Mac).
#
# Historique : PLT-535 puis PLT-655 installaient chaque outil a la main d'apres le
# mise.lock de ce depot. Depuis PLT-925, le pod suit la source unique des outils :
# les modules et le mise.lock de SmadjaPaul/dev-toolchain (depot public) au SHA
# complet ci-dessous, installes par `mise install --locked`. Aucune version n'est
# recopiee ici. Optio 0.26.4 execute ce script a la preparation du pod
# (`cd /workspace/repo && ./.optio/setup.sh`), avant tout agent.
#
# Amorce de mise : binaire de la release officielle, somme de controle ecrite ici
# (meme valeur que MISE_SHA256 de la CI de dev-toolchain). Un binaire mise deja
# present n'est reutilise que si sa somme est celle de la release ; jamais de repli
# sur un binaire de cache sans verification.
#
# Contrat de sortie (inchange) : une ligne par outil (`SETUP_TOOL=OK ...` ou
# `SETUP_TOOL=ABSENT ...`), puis `SETUP_SUMMARY=...`, et un code de retour toujours
# nul : le pod doit demarrer meme si un outil manque (repo-init.sh est en `set -e`).
#
# Variables d'environnement (utilisees par les tests) :
#   OPTIO_SETUP_BIN_DIR   repertoire d'installation (defaut : $HOME/.local/bin)
#   OPTIO_SETUP_DEADLINE  budget total en secondes (defaut : 240 ; la tache en impose 300)
#   OPTIO_SETUP_OS        systeme annonce (defaut : uname -s ; seul Linux est pris en charge)
set -uo pipefail

# Source unique des outils : SHA complet de dev-toolchain, jamais une branche.
readonly DEV_TOOLCHAIN_SHA="ac0f0d0e7150b1f3bf262335f88bc839701e03bc"
readonly DEV_TOOLCHAIN_MODULES=(base kube python node ci)

# mise : version et sommes de controle de la release (SHASUMS256.txt de la release).
readonly MISE_VERSION="2026.12.17"
readonly MISE_SHA256_LINUX_X64="ac8c8d3859655706a4c3961d36371f81f6fed945150c87162c17050894783db8"
readonly MISE_SHA256_LINUX_ARM64="c1a0fa92aa8002c79511d26115eefe2663451b315323ba7107631e388d30f9ec"

# PyYAML : meme version que scripts/optio/preflight.sh ; un paquet precompile doit exister pour le Python du module (3.15).
readonly PYYAML_PACKAGE="pyyaml"
readonly PYYAML_VERSION="6.0.5"

BIN_DIR="${OPTIO_SETUP_BIN_DIR:-$HOME/.local/bin}"
DEADLINE_SECONDS="${OPTIO_SETUP_DEADLINE:-240}"
DOWNLOAD_TIMEOUT_SECONDS="${OPTIO_SETUP_DOWNLOAD_TIMEOUT:-120}"

STARTED_AT="$(date +%s)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/optio-setup.XXXXXX" 2>/dev/null || printf '%s' "${TMPDIR:-/tmp}/optio-setup.$$")"
mkdir -p "$TMP_ROOT" 2>/dev/null || true
trap 'rm -rf "$TMP_ROOT"' EXIT

log() { printf '%s\n' "$*"; }

report_ok() { # outil version etat
  printf 'SETUP_TOOL=OK tool=%s version=%s state=%s\n' "$1" "$2" "$3"
}

report_absent() { # outil version raison [detail]
  printf 'SETUP_TOOL=ABSENT tool=%s version=%s reason=%s' "$1" "$2" "$3"
  if [ -n "${4:-}" ]; then printf ' %s' "$4"; fi
  printf '\n'
}

remaining_seconds() {
  echo $((DEADLINE_SECONDS - ($(date +%s) - STARTED_AT)))
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

blocked() { # raison [detail]
  log "SETUP_SUMMARY=BLOCKED reason=$1${2:+ $2}"
  exit 0
}

# Commande bornee par le budget restant (marge de 15 s pour la fin du script).
# Rend 124 si la borne est atteinte, 125 s'il ne reste pas assez de temps.
bounded() { # commande...
  local left
  left="$(remaining_seconds)"
  [ "$left" -gt 20 ] || return 125
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=5 $((left - 15)) "$@"
  else
    log "SETUP_WARN reason=no_timeout_binary command=$1"
    "$@"
  fi
}

# Lecture courte de mise (liste, chemins) : 10 s au plus, sans le budget d'installation.
quick() { # commande...
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=2 10 "$@"
  else
    "$@"
  fi
}

# Telechargement borne par le budget restant.
download() { # url destination
  local timeout=$DOWNLOAD_TIMEOUT_SECONDS left
  left="$(remaining_seconds)"
  [ "$left" -gt 5 ] || return 1
  [ "$left" -lt "$timeout" ] && timeout=$left
  curl -fsSL --max-time "$timeout" -o "$2" "$1"
}

# Amorce de mise : binaire de la release, somme de controle verifiee avant usage
# (un mise deja present est reutilise seulement si sa somme est celle de la release).
# Rend 0 (pret), 1 (indisponible) ou 2 (somme de controle differente).
ensure_mise() { # plateforme sha256
  local platform=$1 expected=$2 asset url binary="$BIN_DIR/mise" staged
  if [ -x "$binary" ] && [ "$(sha256_of "$binary")" = "$expected" ]; then
    return 0
  fi
  asset="mise-v${MISE_VERSION}-${platform}"
  url="https://github.com/jdx/mise/releases/download/v${MISE_VERSION}/${asset}"
  staged="$TMP_ROOT/$asset"
  download "$url" "$staged" || return 1
  [ "$(sha256_of "$staged")" = "$expected" ] || return 2
  # Ecrit a cote puis renomme : un binaire en cours d'execution ne s'ecrase pas.
  cp "$staged" "$binary.new" && chmod 0755 "$binary.new" && mv -f "$binary.new" "$binary"
}

# Modules et lock de dev-toolchain au SHA, sans git (le depot est public).
fetch_toolchain() { # repertoire
  local dest=$1 archive="$TMP_ROOT/dev-toolchain.tar.gz" m
  mkdir -p "$dest" || return 1
  download "https://codeload.github.com/SmadjaPaul/dev-toolchain/tar.gz/${DEV_TOOLCHAIN_SHA}" "$archive" || return 1
  tar -xzf "$archive" -C "$dest" --strip-components=1 || return 1
  # `include` refuse [settings] : le consommateur porte les siens (ruby precompile).
  {
    echo 'include = ['
    for m in "${DEV_TOOLCHAIN_MODULES[@]}"; do echo "  \"modules/${m}.toml\","; done
    echo ']'
    printf '[settings]\nlockfile = true\n[settings.ruby]\ncompile = false\nprecompiled_url = "jdx/ruby"\nruby_build_repo = "https://github.com/rbenv/ruby-build.git"\nruby_install = false\n'
  } >"$dest/mise.toml"
}

# PyYAML pour les controles du depot, dans le Python de mise (wheel seulement).
install_pyyaml() {
  local python="$BIN_DIR/python3" found log_file
  found="$("$python" -I -c 'import yaml; print(yaml.__version__)' 2>/dev/null || true)"
  if [ "$found" = "$PYYAML_VERSION" ]; then
    report_ok "$PYYAML_PACKAGE" "$PYYAML_VERSION" already_present
    return 0
  fi
  if [ ! -x "$python" ]; then
    report_absent "$PYYAML_PACKAGE" "$PYYAML_VERSION" python_unavailable
    return 1
  fi
  if [ "$(remaining_seconds)" -le 20 ]; then
    report_absent "$PYYAML_PACKAGE" "$PYYAML_VERSION" deadline_exceeded
    return 1
  fi
  log_file="$TMP_ROOT/pyyaml.pip.log"
  if ! bounded "$python" -m pip install --quiet --no-cache-dir --disable-pip-version-check \
    --only-binary=:all: "$PYYAML_PACKAGE==$PYYAML_VERSION" >"$log_file" 2>&1; then
    report_absent "$PYYAML_PACKAGE" "$PYYAML_VERSION" install_failed
    return 1
  fi
  found="$("$python" -I -c 'import yaml; print(yaml.__version__)' 2>/dev/null || true)"
  if [ "$found" != "$PYYAML_VERSION" ]; then
    report_absent "$PYYAML_PACKAGE" "$PYYAML_VERSION" version_mismatch "found=${found:-none}"
    return 1
  fi
  report_ok "$PYYAML_PACKAGE" "$PYYAML_VERSION" installed
  return 0
}

main() {
  local platform sha toolchain_dir installed=0 absent=0 dir file name tool version state listing status install_reason

  [ "${OPTIO_SETUP_OS:-$(uname -s)}" = Linux ] || blocked unsupported_os "os=${OPTIO_SETUP_OS:-$(uname -s)}"
  case "$(uname -m)" in
    x86_64) platform="linux-x64"; sha="$MISE_SHA256_LINUX_X64" ;;
    aarch64 | arm64) platform="linux-arm64"; sha="$MISE_SHA256_LINUX_ARM64" ;;
    *) blocked unsupported_arch "arch=$(uname -m)" ;;
  esac

  mkdir -p "$BIN_DIR" 2>/dev/null || true

  ensure_mise "$platform" "$sha"
  status=$?
  case "$status" in
    0) ;;
    2) blocked mise_checksum_mismatch "version=$MISE_VERSION" ;;
    *) blocked mise_unavailable "version=$MISE_VERSION" ;;
  esac

  toolchain_dir="$TMP_ROOT/dev-toolchain"
  fetch_toolchain "$toolchain_dir" || blocked toolchain_unavailable "sha=$DEV_TOOLCHAIN_SHA"

  export MISE_YES=1 MISE_AUTO_UPDATE=false MISE_AUTO_INSTALL=false MISE_TRUSTED_CONFIG_PATHS="$toolchain_dir"
  # Un echec d'installation n'est pas fatal : les outils deja presents sont lies et
  # chaque outil manquant est signale ABSENT (comme avant PLT-925).
  install_reason=""
  (cd "$toolchain_dir" && bounded "$BIN_DIR/mise" install --locked >"$TMP_ROOT/mise.log" 2>&1)
  case $? in
    0) ;;
    124 | 137) install_reason="mise_install_timeout" ;;
    125) install_reason="deadline_exceeded" ;;
    *) install_reason="mise_install_failed" ;;
  esac
  if [ -n "$install_reason" ]; then
    log "SETUP_WARN reason=$install_reason log_tail=$(tail -n 3 "$TMP_ROOT/mise.log" 2>/dev/null | tr '\n' ' ')"
  fi

  # Executables de chaque outil installe, liens dans BIN_DIR (en tete du PATH des taches).
  while IFS= read -r dir; do
    [ -d "$dir" ] || continue
    for file in "$dir"/*; do
      [ -f "$file" ] && [ -x "$file" ] || continue
      name="$(basename "$file")"
      [ "$name" = mise ] && continue
      ln -sf "$file" "$BIN_DIR/$name"
    done
  done < <(cd "$toolchain_dir" && quick "$BIN_DIR/mise" bin-paths 2>/dev/null)

  listing="$(cd "$toolchain_dir" && quick "$BIN_DIR/mise" ls --current 2>/dev/null | awk '{ s = ($3 == "(missing)") ? "missing" : "ok"; print $1 "\t" $2 "\t" s }')"
  while IFS=$'\t' read -r tool version state; do
    [ -n "$tool" ] || continue
    if [ "$state" = ok ]; then
      report_ok "$tool" "$version" installed
      installed=$((installed + 1))
    else
      report_absent "$tool" "$version" "${install_reason:-not_installed}"
      absent=$((absent + 1))
    fi
  done <<<"$listing"
  if [ -n "$install_reason" ] && [ "$absent" -eq 0 ]; then
    report_absent dev-toolchain "$DEV_TOOLCHAIN_SHA" "$install_reason"
    absent=$((absent + 1))
  elif [ -z "$listing" ]; then
    # Installation sans erreur mais aucune liste d'outils : signale-le, ne le tais pas.
    log "SETUP_WARN reason=empty_tool_listing"
    report_absent dev-toolchain "$DEV_TOOLCHAIN_SHA" empty_tool_listing
    absent=$((absent + 1))
  fi

  if install_pyyaml; then
    installed=$((installed + 1))
  else
    absent=$((absent + 1))
  fi

  log "SETUP_SUMMARY=DONE tools=$((installed + absent)) installed=$installed absent=$absent source=dev-toolchain sha=$DEV_TOOLCHAIN_SHA duration_seconds=$(($(date +%s) - STARTED_AT)) deadline_seconds=$DEADLINE_SECONDS"
  exit 0
}

main "$@"
