#!/usr/bin/env bash
# PLT-925 : le setup du pod d'agent installe les outils de dev-toolchain par mise.
#
# Le test est hermetique : `curl` est remplace par un stub qui sert des fixtures
# locales (faux binaire mise, faux tarball dev-toolchain), les sommes de controle
# du script sont remplacees par celles des fixtures dans une copie, et aucun fichier
# du depot reel n'est ecrit. Il verifie le contrat de sortie, la verification de la
# somme de controle de mise, le SHA complet, et que le pod demarre toujours (code 0).
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
setup_script="$repo_root/.optio/setup.sh"

fail() {
  echo "OPTIO_SETUP_TEST=FAIL $*" >&2
  exit 1
}

assert_contains() { # sortie motif
  [[ "$1" == *"$2"* ]] || fail "reason=missing_output pattern=$2 output=[$1]"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# --- 1. Source unique : SHA complet, aucun outil ni version recopies ----------------
grep -Eq '^readonly DEV_TOOLCHAIN_SHA="[0-9a-f]{40}"$' "$setup_script" || fail "reason=sha_not_full"
if grep -q 'refs/heads\|/main\b' "$setup_script"; then fail "reason=branch_reference"; fi
for tool in kubectl helm jq shellcheck; do
  if grep -Eq "\"?$tool\"? *= *\"[0-9]" "$setup_script"; then fail "reason=version_copied tool=$tool"; fi
done

# --- 2. Installation hermetique ----------------------------------------------------
tmp="$(mktemp -d "${TMPDIR:-/tmp}/optio-setup-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fx="$tmp/fixtures"
mkdir -p "$fx/toolchain/modules" "$fx/installs/jq/bin" "$fx/installs/python/bin" "$tmp/stub"

# Faux mise : annonce la version voulue, installe sans reseau, liste jq et python.
cat >"$fx/mise" <<EOF
#!/usr/bin/env bash
case "\$1" in
  --version) echo "2026.12.2 linux-x64 (test)" ;;
  install)
    # Le mise.toml genere doit inclure les cinq modules ; sinon l'installation echoue.
    for m in base kube python node ci; do grep -q "modules/\$m.toml" mise.toml || { echo "module \$m absent" >&2; exit 4; }; done
    grep -q '^include = \[' mise.toml || exit 4
    [ -n "\${FAKE_MISE_SLEEPS:-}" ] && sleep 30
    if [ -n "\${FAKE_MISE_INSTALL_FAILS:-}" ]; then echo boom >&2; exit 1; fi
    [ "\${2:-}" = "--locked" ] || exit 2 ;;
  bin-paths) echo "$fx/installs/jq/bin"; echo "$fx/installs/python/bin" ;;
  ls)
    [ -n "\${FAKE_MISE_LS_EMPTY:-}" ] && exit 0
    if [ -n "\${FAKE_MISE_INSTALL_FAILS:-}" ]; then
      printf 'jq  1.8.2  mise.toml  1.8.2\nkubectl  1.38.0 (missing)  mise.toml  1.38.0\n'
    else
      printf 'jq  1.8.2  mise.toml  1.8.2\npython  3.12.13  mise.toml  3.12\n'
    fi ;;
  *) exit 3 ;;
esac
EOF
printf '#!/usr/bin/env bash\necho jq-1.8.2\n' >"$fx/installs/jq/bin/jq"
cat >"$fx/installs/python/bin/python3" <<'EOF'
#!/usr/bin/env bash
# Faux python3 : PyYAML deja present a la bonne version.
case "$*" in *yaml*) echo 6.0.5 ;; *) echo "Python 3.12.13" ;; esac
EOF
chmod +x "$fx/mise" "$fx/installs/jq/bin/jq" "$fx/installs/python/bin/python3"
for m in base kube python node ci; do printf '[tools]\n' >"$fx/toolchain/modules/$m.toml"; done
(cd "$fx" && mkdir -p pack/dev-toolchain-sha && cp -R toolchain/modules pack/dev-toolchain-sha/ && tar -czf dev-toolchain.tar.gz -C pack dev-toolchain-sha)

good_sum="$(sha256_of "$fx/mise")"

# Stub de curl : sert les fixtures, ne sort jamais sur le reseau.
cat >"$tmp/stub/curl" <<EOF
#!/usr/bin/env bash
out="" url=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) out="\$2"; shift 2 ;; --max-time) shift 2 ;; -*) shift ;; *) url="\$1"; shift ;; esac
done
echo "\$url" >>"$tmp/curl.log"
case "\$url" in
  https://github.com/jdx/mise/releases/download/v2026.12.17/mise-v2026.12.17-linux-*) cp "$fx/\${FAKE_MISE_ASSET:-mise}" "\$out" ;;
  https://codeload.github.com/SmadjaPaul/dev-toolchain/tar.gz/*) [ -n "\${FAKE_TOOLCHAIN_DOWN:-}" ] && exit 22; cp "$fx/dev-toolchain.tar.gz" "\$out" ;;
  *) echo "hote non prevu: \$url" >&2; exit 22 ;;
esac
EOF
chmod +x "$tmp/stub/curl"

# Copie du script avec les sommes de controle des fixtures.
fake_repo="$tmp/repo"
mkdir -p "$fake_repo/.optio"
sed -e "s/^readonly MISE_SHA256_LINUX_X64=.*/readonly MISE_SHA256_LINUX_X64=\"$good_sum\"/" \
  -e "s/^readonly MISE_SHA256_LINUX_ARM64=.*/readonly MISE_SHA256_LINUX_ARM64=\"$good_sum\"/" \
  "$setup_script" >"$fake_repo/.optio/setup.sh"
chmod +x "$fake_repo/.optio/setup.sh"

run_setup() { # sous-repertoire d'installation [variables...]
  local bin="$tmp/$1"
  shift
  mkdir -p "$bin"
  (cd "$fake_repo" && env OPTIO_SETUP_OS=Linux OPTIO_SETUP_BIN_DIR="$bin" PATH="$tmp/stub:$PATH" "$@" ./.optio/setup.sh)
}

# Cas nominal.
output="$(run_setup bin-ok)"
code=$?
[ "$code" -eq 0 ] || fail "reason=nonzero_exit code=$code"
assert_contains "$output" "SETUP_TOOL=OK tool=jq version=1.8.2 state=installed"
assert_contains "$output" "SETUP_TOOL=OK tool=python version=3.12.13 state=installed"
assert_contains "$output" "SETUP_TOOL=OK tool=pyyaml version=6.0.5 state=already_present"
assert_contains "$output" "SETUP_SUMMARY=DONE"
assert_contains "$output" "source=dev-toolchain"
[ -x "$tmp/bin-ok/mise" ] || fail "reason=mise_not_installed"
[ "$("$tmp/bin-ok/jq")" = "jq-1.8.2" ] || fail "reason=tool_link_missing"
grep -q "codeload.github.com/SmadjaPaul/dev-toolchain/tar.gz/[0-9a-f]\{40\}$" "$tmp/curl.log" || fail "reason=toolchain_not_at_full_sha"

# Somme de controle de mise differente : refus explicite, aucun repli, pod demarre.
printf '#!/usr/bin/env bash\necho tampered\n' >"$fx/mise-bad"
output="$(run_setup bin-bad FAKE_MISE_ASSET=mise-bad)"
code=$?
[ "$code" -eq 0 ] || fail "reason=nonzero_exit_on_bad_checksum code=$code"
assert_contains "$output" "SETUP_SUMMARY=BLOCKED reason=mise_checksum_mismatch"
[ ! -e "$tmp/bin-bad/mise" ] || fail "reason=unverified_mise_installed"

# dev-toolchain illisible.
output="$(run_setup bin-down FAKE_TOOLCHAIN_DOWN=1)"
code=$?
[ "$code" -eq 0 ] || fail "reason=nonzero_exit_on_download_failure code=$code"
assert_contains "$output" "SETUP_SUMMARY=BLOCKED reason=toolchain_unavailable"

# Echec de mise install : signale outil par outil, les outils presents sont lies, jamais fatal.
output="$(run_setup bin-fail FAKE_MISE_INSTALL_FAILS=1)"
code=$?
[ "$code" -eq 0 ] || fail "reason=nonzero_exit_on_install_failure code=$code"
assert_contains "$output" "SETUP_WARN reason=mise_install_failed"
assert_contains "$output" "SETUP_TOOL=OK tool=jq version=1.8.2 state=installed"
assert_contains "$output" "SETUP_TOOL=ABSENT tool=kubectl version=1.38.0 reason=mise_install_failed"
assert_contains "$output" "SETUP_SUMMARY=DONE"
[ "$("$tmp/bin-fail/jq")" = "jq-1.8.2" ] || fail "reason=present_tool_not_linked_after_failure"

# mise bloque : la borne de duree l'interrompt, le pod demarre.
if command -v timeout >/dev/null 2>&1; then
  start=$(date +%s)
  output="$(run_setup bin-slow FAKE_MISE_SLEEPS=1 OPTIO_SETUP_DEADLINE=25)"
  code=$?
  [ "$code" -eq 0 ] || fail "reason=nonzero_exit_on_timeout code=$code"
  [ $(($(date +%s) - start)) -lt 25 ] || fail "reason=install_not_bounded"
  assert_contains "$output" "reason=mise_install_timeout"
fi

# mise deja present avec la bonne somme : pas de nouveau telechargement.
: >"$tmp/curl.log"
run_setup bin-ok >/dev/null
if grep -q "jdx/mise" "$tmp/curl.log"; then fail "reason=mise_downloaded_again"; fi

# Installation sans erreur mais liste d'outils vide : signale, ne tait pas.
output="$(run_setup bin-empty FAKE_MISE_LS_EMPTY=1)"
assert_contains "$output" "SETUP_WARN reason=empty_tool_listing"
assert_contains "$output" "SETUP_TOOL=ABSENT tool=dev-toolchain"

# Systeme non Linux.
output="$(run_setup bin-os OPTIO_SETUP_OS=Darwin)"
assert_contains "$output" "SETUP_SUMMARY=BLOCKED reason=unsupported_os"

# Budget epuise : le setup s'arrete et le pod demarre quand meme.
output="$(run_setup bin-late OPTIO_SETUP_DEADLINE=0)"
code=$?
[ "$code" -eq 0 ] || fail "reason=nonzero_exit_on_deadline code=$code"
assert_contains "$output" "SETUP_SUMMARY=BLOCKED reason=mise_unavailable"

echo "OPTIO_SETUP_TEST=PASS"
