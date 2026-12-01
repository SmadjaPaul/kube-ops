#!/usr/bin/env bash
# PLT-655 : le setup du pod d'agent installe helm, kubectl et node.
#
# Pourquoi : depuis PLT-541 (26/11), les pods d'agents sortent en 443 public : les
# hotes officiels de helm (get.helm.sh), de kubectl (dl.k8s.io) et de node
# (nodejs.org) sont joignables. Le setup doit donc installer ces trois outils aux
# versions de `mise.toml`, avec la somme de controle de `mise.lock`, sans jamais
# empecher le pod de demarrer.
#
# Le test est hermetique : `curl` est remplace par un stub qui sert des fixtures
# locales, le contrat d'outils est une copie de `mise.lock` dans un depot factice,
# et aucun fichier du depot reel n'est ecrit.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
setup_script="$repo_root/.optio/setup.sh"
preflight_script="$repo_root/scripts/optio/preflight.sh"

fail() {
  echo "OPTIO_SETUP_TEST=FAIL $*" >&2
  exit 1
}

assert_contains() { # sortie motif
  [[ "$1" == *"$2"* ]] || fail "reason=missing_output pattern=$2"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# --- 1. Le meme contrat d'hotes dans les deux scripts ----------------------------
read_allowed_hosts() { # fichier
  awk '
    /^readonly ALLOWED_HOSTS=\(/ { inside = 1; next }
    inside && /^\)/ { exit }
    inside {
      line = $0
      sub(/#.*$/, "", line)
      gsub(/^[ \t]+|[ \t]+$/, "", line)
      if (line != "") print line
    }
  ' "$1" | sort
}

setup_hosts="$(read_allowed_hosts "$setup_script")"
preflight_hosts="$(read_allowed_hosts "$preflight_script")"
[[ "$setup_hosts" == "$preflight_hosts" ]] ||
  fail "reason=allowlists_differ setup=[$setup_hosts] preflight=[$preflight_hosts]"
for host in get.helm.sh dl.k8s.io nodejs.org; do
  grep -qx "$host" <<<"$setup_hosts" || fail "reason=host_not_allowed host=$host"
done

# --- 2. Les recettes du setup et son budget de demarrage --------------------------
for tool in helm kubectl node; do
  grep -q "'$tool|" "$setup_script" || fail "reason=tool_missing_from_recipes tool=$tool"
done
grep -q 'OPTIO_SETUP_DEADLINE:-240' "$setup_script" || fail "reason=deadline_default_changed"

# --- 3. mise.lock fournit URL et somme pour les trois outils, sur les deux plateformes
lock_entry() { # outil plateforme : "url<TAB>sha256"
  awk -v plat="$2" -v want="$1" '
    /^\[\[tools\.[A-Za-z0-9._-]+\]\]$/ {
      name = $0
      sub(/^\[\[tools\./, "", name)
      sub(/\]\]$/, "", name)
      current = (name == want)
      next
    }
    /^\[tools\..*"platforms\.[^"]+"\]$/ {
      section = $0
      sub(/^.*"platforms\./, "", section)
      sub(/"\].*$/, "", section)
      in_platform = (current && section == plat)
      next
    }
    in_platform && /^url = "/ {
      value = $0
      sub(/^url = "/, "", value)
      sub(/"$/, "", value)
      url = value
      next
    }
    in_platform && /^checksum = "/ {
      value = $0
      sub(/^checksum = "/, "", value)
      sub(/"$/, "", value)
      sub(/^sha256:/, "", value)
      checksum = value
      next
    }
    END {
      if (url != "" || checksum != "") printf "%s\t%s\n", url, checksum
    }
  ' "$repo_root/mise.lock"
}

for tool in helm kubectl node; do
  for platform in linux-x64 linux-arm64; do
    entry="$(lock_entry "$tool" "$platform")"
    [[ -n "$entry" ]] || fail "reason=lock_entry_missing tool=$tool platform=$platform"
    url="${entry%%$'\t'*}"
    sha="${entry##*$'\t'}"
    [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || fail "reason=lock_checksum_missing tool=$tool platform=$platform"
    host="${url#*://}"
    host="${host%%/*}"
    grep -qx "$host" <<<"$setup_hosts" || fail "reason=lock_host_not_allowed tool=$tool host=$host"
  done
done

# --- 4. Installation hermetique : faux depot, faux curl, fixtures locales ---------
tmp="$(mktemp -d "${TMPDIR:-/tmp}/optio-setup-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

case "$(uname -m)" in
  x86_64) platform="linux-x64" ;;
  aarch64 | arm64) platform="linux-arm64" ;;
  *) echo "OPTIO_SETUP_TEST=SKIP reason=unsupported_arch"; exit 0 ;;
esac

fake_repo="$tmp/repo"
mkdir -p "$fake_repo/.optio" "$tmp/bin" "$tmp/fixtures" "$tmp/shadow"
cp "$setup_script" "$fake_repo/.optio/setup.sh"

# Fixture : archive tar.gz contenant un faux binaire qui annonce sa version.
make_tar_fixture() { # sortie nom_binaire version
  local out=$1 name=$2 version=$3 build="$tmp/build-$2"
  rm -rf "$build"
  mkdir -p "$build/pkg"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s"\n' "$version" >"$build/pkg/$name"
  chmod 0755 "$build/pkg/$name"
  tar -czf "$out" -C "$build" pkg
}

make_tar_fixture "$tmp/fixtures/helm.tar.gz" helm v4.3.2
make_tar_fixture "$tmp/fixtures/node.tar.gz" node v26.13.1
make_tar_fixture "$tmp/fixtures/yq.tar.gz" yq v4.54.3
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "Client Version: v1.37.2"\n' >"$tmp/fixtures/kubectl"
chmod 0755 "$tmp/fixtures/kubectl"

cat >"$fake_repo/mise.lock" <<EOF
[[tools.helm]]
version = "4.3.2"

[tools.helm."platforms.$platform"]
checksum = "sha256:$(sha256_of "$tmp/fixtures/helm.tar.gz")"
url = "https://get.helm.sh/helm-v4.3.2-linux-amd64.tar.gz"

[[tools.kubectl]]
version = "1.37.2"

[tools.kubectl."platforms.$platform"]
checksum = "sha256:$(sha256_of "$tmp/fixtures/kubectl")"
url = "https://dl.k8s.io/v1.37.2/bin/linux/amd64/kubectl"

[[tools.node]]
version = "26.13.1"

[tools.node."platforms.$platform"]
checksum = "sha256:$(sha256_of "$tmp/fixtures/node.tar.gz")"
url = "https://nodejs.org/dist/v26.13.1/node-v26.13.1-linux-x64.tar.gz"

[[tools.yq]]
version = "4.54.3"

[tools.yq."platforms.$platform"]
checksum = "sha256:0000000000000000000000000000000000000000000000000000000000000000"
url = "https://github.com/mikefarah/yq/releases/download/v4.54.3/yq_linux_amd64.tar.gz"

[[tools.kubeconform]]
version = "0.8.0"

[tools.kubeconform."platforms.$platform"]
checksum = "sha256:0000000000000000000000000000000000000000000000000000000000000000"
url = "https://github.com/yannh/kubeconform/releases/download/v0.8.0/kubeconform-linux-amd64.tar.gz"
EOF

# Stub de curl : sert les fixtures, ne sort jamais sur le reseau.
cat >"$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --retry | --retry-delay | --connect-timeout | --max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  *helm*) source="$STUB_FIXTURES/helm.tar.gz" ;;
  *kubectl*) source="$STUB_FIXTURES/kubectl" ;;
  *node*) source="$STUB_FIXTURES/node.tar.gz" ;;
  *yq*) source="$STUB_FIXTURES/yq.tar.gz" ;;
  *) exit 22 ;;
esac
[ -f "$source" ] || exit 22
cp "$source" "$out"
STUB
chmod 0755 "$tmp/bin/curl"

# Faux binaires a la mauvaise version : aucun outil reel ne peut passer pour
# deja installe, le resultat du test ne depend pas de l'image.
for name in jq yq just kustomize shellcheck python3 kubeconform rg prek gitleaks vale kyverno helm kubectl node; do
  printf '#!/usr/bin/env bash\nprintf "0.0.1\\n"\n' >"$tmp/shadow/$name"
  chmod 0755 "$tmp/shadow/$name"
done

run_setup() { # budget_secondes repertoire_binaires
  OPTIO_SETUP_BIN_DIR="$2" \
    OPTIO_SETUP_DEADLINE="$1" \
    STUB_FIXTURES="$tmp/fixtures" \
    PATH="$tmp/shadow:$tmp/bin:$PATH" \
    bash "$fake_repo/.optio/setup.sh"
}

status=0
output="$(run_setup 240 "$tmp/out")" || status=$?
[[ "$status" -eq 0 ]] || fail "reason=nonzero_exit status=$status output=$output"
assert_contains "$output" "SETUP_TOOL=OK tool=helm version=4.3.2 state=installed"
assert_contains "$output" "SETUP_TOOL=OK tool=kubectl version=1.37.2 state=installed"
assert_contains "$output" "SETUP_TOOL=OK tool=node version=26.13.1 state=installed"
assert_contains "$output" "SETUP_TOOL=ABSENT tool=yq version=4.54.3 reason=checksum_mismatch"
assert_contains "$output" "SETUP_TOOL=ABSENT tool=kubeconform version=0.8.0 reason=download_failed"
assert_contains "$output" "SETUP_SUMMARY=DONE"
[[ -x "$tmp/out/helm" ]] || fail "reason=helm_not_installed"
[[ -x "$tmp/out/kubectl" ]] || fail "reason=kubectl_not_installed"
[[ -x "$tmp/out/node" ]] || fail "reason=node_not_installed"
[[ ! -e "$tmp/out/yq" ]] || fail "reason=yq_installed_despite_checksum_mismatch"
assert_contains "$("$tmp/out/helm" version --short)" "v4.3.2"
assert_contains "$("$tmp/out/kubectl" version --client)" "v1.37.2"

# --- 5. Budget de demarrage : epuise, le setup s'arrete et le pod demarre quand meme
started_at="$(date +%s)"
status=0
output="$(run_setup 1 "$tmp/out-budget")" || status=$?
[[ "$status" -eq 0 ]] || fail "reason=budget_nonzero_exit status=$status output=$output"
assert_contains "$output" "reason=deadline_exceeded"
[[ ! -e "$tmp/out-budget/helm" ]] || fail "reason=installed_after_budget"
[[ $(( $(date +%s) - started_at )) -lt 30 ]] || fail "reason=budget_overrun"

printf '%s\n' 'OPTIO_SETUP_TEST=PASS'
