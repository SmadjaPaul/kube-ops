# Runner commun des scale sets ARC (kube-ops, homelab-infra, homelab-iac-pilot,
# website, agent-harness). Image officielle actions-runner (pin par digest) plus
# la boite a outils des depots, preinstallee : un job ne telecharge plus rien
# (l'egress des scale sets refuse la plupart des hotes de telechargement et
# chaque telechargement coutait 20 a 90 s par job).
#
#   - apt : libatomic1 (Node 26+), xz-utils, python3/pip/venv, curl, unzip.
#   - mise : mise.toml + mise.lock de ce dossier (shellcheck, jq, yq, gh, tofu,
#     tflint, pre-commit, gitleaks, zizmor, helm, kustomize, kubeconform,
#     kyverno, pnpm, Node 24/26, ruby...), installes en mode --locked dans
#     /usr/local/share/mise/installs. mise lit ce dossier partage a l'execution :
#     `mise install --locked` d'un depot dont le mise.lock est identique est un
#     no-op ; une version differente ne telecharge que l'outil modifie.
#   - liens dans /usr/local/bin pour les jobs sans mise (agent-harness, website).
#   - Node dans /opt/hostedtoolcache : actions/setup-node le trouve sans
#     telechargement (versions 24, 26).
#   - Chromium de Playwright (website) et le CLI claude (agent-harness).
#   - drift.py dans /usr/local/share/arc-ci-runner (derive lue par les jobs, sans
#     telechargement).
# Multi-arch (linux/amd64 et linux/arm64) : TARGETARCH choisit le binaire mise et
# le dossier d'arch du cache d'outils (x64 ou arm64, comme os.arch() de
# setup-node). mise.lock porte linux-x64 et linux-arm64 pour chaque outil binaire.
# Build natif par arch (runner ubuntu-24.04-arm), voir image-build.yaml.
# Rien de prive, aucun secret dans l'image.
# Playwright : version de website (scripts/visual/playwright-version.txt), reportee
# a la main dans mise.toml (env.PLAYWRIGHT_VERSION) et lue au build.
FROM ghcr.io/actions/actions-runner:2.338.0@sha256:4ffadc0002b2581327e06101fc8c06cd189232baf79fe561fac9caeb76f5e807

ARG IMAGE_VERSION=tools1
ARG MISE_VERSION=2026.12.17 # renovate: datasource=github-releases depName=jdx/mise
# PLT-925 : SHA complet de SmadjaPaul/dev-toolchain (source unique des outils, comme sur le Mac).
ARG DEV_TOOLCHAIN_SHA=ac0f0d0e7150b1f3bf262335f88bc839701e03bc
# security : semgrep et osv-scanner, sinon retéléchargés à chaque job (PLT-1074).
ARG DEV_TOOLCHAIN_MODULES="base kube iac python node ci security"
# Fourni par BuildKit (amd64 ou arm64) ; vide avec le builder classique, d'ou le
# repli sur dpkg --print-architecture.
ARG TARGETARCH

LABEL io.github.smadjapaul.arc-ci-runner.manifest="/etc/arc-ci-runner/tools.json"

USER root

ENV AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache \
    PLAYWRIGHT_BROWSERS_PATH=/opt/playwright-browsers \
    MISE_SHARED_INSTALL_DIRS=/usr/local/share/mise/installs \
    MISE_AUTO_UPDATE=false \
    MISE_YES=1

COPY mise.toml mise.lock package.json package-lock.json /opt/ci-build/
COPY drift.py /usr/local/share/arc-ci-runner/drift.py
COPY verify-install.py /usr/local/share/arc-ci-runner/verify-install.py

RUN set -eux; \
    # Arch cible : nom de l'asset mise et dossier du cache d'outils (x64 / arm64).
    arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    case "$arch" in \
        amd64) tool_arch=x64 ;; \
        arm64) tool_arch=arm64 ;; \
        *) echo "arch non supportee : $arch" >&2; exit 1 ;; \
    esac; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl unzip xz-utils libatomic1 \
        python3 python3-pip python3-venv; \
    # mise : binaire de la release, somme de controle de la meme release.
    cd /tmp; \
    base="https://github.com/jdx/mise/releases/download/v${MISE_VERSION}"; \
    asset="mise-v${MISE_VERSION}-linux-${tool_arch}"; \
    curl -fsSLO "$base/$asset"; \
    curl -fsSLO "$base/SHASUMS256.txt"; \
    grep " \./${asset}\$" SHASUMS256.txt | sed "s# \./# #" | sha256sum -c -; \
    install -m 0755 "$asset" /usr/local/bin/mise; \
    rm -f "$asset" SHASUMS256.txt; \
    chmod 0644 /usr/local/share/arc-ci-runner/drift.py; \
    # Toolchain verrouillee, installee dans le dossier partage.
    cd /opt/ci-build; \
    export MISE_DATA_DIR=/usr/local/share/mise MISE_TRUSTED_CONFIG_PATHS=/opt/ci-build; \
    mise install --locked; \
    # PLT-925 : modules et lock de dev-toolchain au SHA epingle (meme source que le Mac).
    # Aucune version recopiee ici : le lock du SHA fait foi. Le depot est public.
    mkdir -p /opt/dev-toolchain; \
    curl -fsSL "https://codeload.github.com/SmadjaPaul/dev-toolchain/tar.gz/${DEV_TOOLCHAIN_SHA}" \
        | tar -xz -C /opt/dev-toolchain --strip-components=1; \
    cd /opt/dev-toolchain; \
    { echo 'include = ['; for m in ${DEV_TOOLCHAIN_MODULES}; do echo "  \"modules/${m}.toml\","; done; echo ']'; \
      printf '[settings]\nlockfile = true\n[settings.ruby]\ncompile = false\nprecompiled_url = "jdx/ruby"\nruby_build_repo = "https://github.com/rbenv/ruby-build.git"\nruby_install = false\n'; } > mise.toml; \
    MISE_TRUSTED_CONFIG_PATHS=/opt/dev-toolchain mise install --locked; \
    cd /opt/ci-build; \
    PLAYWRIGHT_VERSION="$(python3 -c 'import tomllib; print(tomllib.load(open("mise.toml", "rb"))["env"]["PLAYWRIGHT_VERSION"])')"; \
    export PLAYWRIGHT_VERSION; \
    for t in shellcheck shfmt jq yq gh gitleaks tofu terraform tflint terraform-docs \
             pre-commit prek yamllint zizmor helm kustomize kubeconform kyverno pnpm just uv \
             actionlint conftest markdownlint-cli2 rg kubectl talosctl vale ruff; do \
        ln -sf "$(mise which "$t")" "/usr/local/bin/$t"; \
    done; \
    # Node : un dossier par version dans le cache d'outils de GitHub Actions,
    # sous l'arch que setup-node cherche (os.arch() : x64 ou arm64).
    for d in /usr/local/share/mise/installs/node/*; do \
        # mise cree aussi des alias (24.22 -> 24.22.3) : on les ignore.
        [ -L "$d" ] && continue; \
        v="$(basename "$d")"; \
        mkdir -p "$AGENT_TOOLSDIRECTORY/node/$v"; \
        ln -s "$d" "$AGENT_TOOLSDIRECTORY/node/$v/$tool_arch"; \
        touch "$AGENT_TOOLSDIRECTORY/node/$v/$tool_arch.complete"; \
    done; \
    node24="$(find /usr/local/share/mise/installs/node -mindepth 1 -maxdepth 1 -type d -name '24.*')"; \
    ln -sf "$node24/bin/node" /usr/local/bin/node; \
    ln -sf "$node24/bin/npm" /usr/local/bin/npm; \
    ln -sf "$node24/bin/npx" /usr/local/bin/npx; \
    export PATH="$node24/bin:$PATH"; \
    # CLI claude (agent-harness : `claude plugin validate`), versions via package-lock.
    mkdir -p /opt/ci-npm; cp package.json package-lock.json /opt/ci-npm/; \
    npm ci --prefix /opt/ci-npm --no-audit --no-fund; \
    ln -sf /opt/ci-npm/node_modules/.bin/claude /usr/local/bin/claude; \
    # Chromium et ses bibliotheques systeme, version de Playwright du depot website.
    npm install --prefix /opt/playwright-cli --no-audit --no-fund "playwright@${PLAYWRIGHT_VERSION}"; \
    /opt/playwright-cli/node_modules/.bin/playwright install chromium --with-deps; \
    # Manifeste des versions embarquees (lu par le workflow de derive et les CI).
    mkdir -p /etc/arc-ci-runner; \
    mise ls --installed --json | jq --arg version "$PLAYWRIGHT_VERSION" '.playwright = [{"version": $version}]' > /etc/arc-ci-runner/tools.json; \
    MISE_OFFLINE=1 MISE_LOCKED=1 MISE_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false MISE_DATA_DIR=/usr/local/share/mise \
        MISE_TRUSTED_CONFIG_PATHS=/opt/ci-build \
        python3 /usr/local/share/arc-ci-runner/verify-install.py /opt/ci-build/mise.lock; \
    chown -R 1001:1001 "$AGENT_TOOLSDIRECTORY" "$PLAYWRIGHT_BROWSERS_PATH"; \
    rm -rf /var/lib/apt/lists/* /root/.npm /root/.cache /tmp/*

# Meme utilisateur non root (uid 1001) que l'image amont et que le securityContext
# des scale sets. Controle de l'image : tous les outils tournent sans reseau et
# `mise install --locked` ne telecharge rien depuis un HOME vierge.
USER runner
RUN set -eux; \
    export HOME="$(mktemp -d)"; \
    cd /opt/ci-build; \
    MISE_OFFLINE=1 MISE_TRUSTED_CONFIG_PATHS=/opt/ci-build mise install --locked; \
    (cd /opt/dev-toolchain && MISE_OFFLINE=1 MISE_TRUSTED_CONFIG_PATHS=/opt/dev-toolchain mise install --locked); \
    shellcheck --version | grep -q 0.12.0; \
    node --version | grep -q '^v24\.22\.3$'; \
    test -s /etc/arc-ci-runner/tools.json; \
    # Le cache d'outils est sous l'arch que setup-node calcule (process.arch).
    test -x "$AGENT_TOOLSDIRECTORY/node/24.22.3/$(node -p process.arch)/bin/node"; \
    python3 /usr/local/share/arc-ci-runner/drift.py --local /opt/ci-build; \
    # Chaine ou liste : le lien /usr/local/bin/pnpm suit la premiere version (mise which). \
    pnpm --version | grep -qx "$(sed -n 's/^"npm:pnpm" = \[*"\([^"]*\)".*/\1/p' /opt/ci-build/mise.toml)"; \
    tofu version | head -1; \
    zizmor --version; helm version --short; kustomize version; kubeconform -v; kyverno version; \
    expected_gh="$(MISE_OFFLINE=1 MISE_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false mise exec -- gh --version | head -1)"; \
    test "$(gh --version | head -1)" = "$expected_gh"; \
    expected_talosctl="$(MISE_OFFLINE=1 MISE_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false mise exec -- talosctl version --client)"; \
    test "$(talosctl version --client)" = "$expected_talosctl"; \
    yq --version; jq --version; gitleaks version; tflint --version; \
    pre-commit --version; expected_prek="$(MISE_OFFLINE=1 MISE_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false mise exec -- prek --version)"; \
    test "$(prek --version)" = "$expected_prek"; \
    expected_ruff="$(MISE_OFFLINE=1 MISE_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false mise exec -- ruff --version)"; \
    test "$(ruff --version)" = "$expected_ruff"; \
    claude --version; \
    test -x "$(find "$PLAYWRIGHT_BROWSERS_PATH" -name chrome -type f | head -1)"
