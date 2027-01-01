# syntax=docker/dockerfile:1

# SimpleLogin (AGPL-3.0), alias e-mail des proches (PRD-236). L'image amont `simplelogin/app-ci` n'existe qu'en
# linux/amd64 (Dockerfile amont : `--platform=linux/amd64`, uv x86_64) ; OKE tourne sur des noeuds A1 arm64.
# Cette image reprend le Dockerfile amont du tag v4.85.4 sans le verrou de plateforme, avec l'archive uv de la
# plateforme de build (sommes SHA-256 lues dans les fichiers .sha256 de la version uv 0.10.12). Amont epingle par
# commit. Retirer cette image quand l'amont publie une image multi-plateforme.
FROM node:10.17.0-alpine@sha256:da8161962573bd6ab16b54a9bfa81a263458e5199074d0678d0556376b22bd22 AS src
ARG IMAGE_VERSION=4.85.4 # renovate: github-releases=simple-login/app
ARG UPSTREAM_COMMIT=3e41a96
RUN apk add --no-cache git ca-certificates
WORKDIR /code
RUN git clone --branch "v${IMAGE_VERSION}" https://github.com/simple-login/app.git . \
    && test "$(git rev-parse --short=7 HEAD)" = "${UPSTREAM_COMMIT}" \
    && rm -rf .git
WORKDIR /code/static
RUN npm ci

FROM ubuntu:22.04@sha256:f8094bc50f643efc04935a4bc01e4050c7e117cfaefc6653c8215aa876f7762f

ARG TARGETARCH
ARG UV_VERSION="0.10.12"
ARG UV_HASH_AMD64="ec72570c9d1f33021aa80b176d7baba390de2cfeb1abcbefca346d563bf17484"
ARG UV_HASH_ARM64="0ed7d20f49f6b9b60d45fdfcac28f3ac01a671a6ef08672401ed2833423fea2a"

ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONUNBUFFERED=1
ENV UV_COMPILE_BYTECODE=1
ENV UV_PYTHON_INSTALL_DIR=/opt/uv/python

WORKDIR /code

COPY --from=src /code/pyproject.toml /code/uv.lock /code/.python-version ./

RUN set -eu; \
    case "${TARGETARCH}" in \
      amd64) uv_arch=x86_64; uv_hash="${UV_HASH_AMD64}" ;; \
      arm64) uv_arch=aarch64; uv_hash="${UV_HASH_ARM64}" ;; \
      *) echo "plateforme non prise en charge: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    apt-get update \
    && apt-get install -y curl netcat-traditional gcc python3-dev gnupg git libre2-dev build-essential pkg-config cmake ninja-build bash clang swaks \
    && curl -sSL "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-${uv_arch}-unknown-linux-gnu.tar.gz" > uv.tar.gz \
    && echo "${uv_hash}  uv.tar.gz" | sha256sum -c - \
    && tar xf uv.tar.gz -C /tmp/ \
    && mv "/tmp/uv-${uv_arch}-unknown-linux-gnu/uv" /usr/bin/uv \
    && mv "/tmp/uv-${uv_arch}-unknown-linux-gnu/uvx" /usr/bin/uvx \
    && rm -rf /tmp/uv* uv.tar.gz \
    && uv python install "$(cat .python-version)" \
    && export CMAKE_POLICY_VERSION_MINIMUM=3.5 \
    && uv sync --locked \
    && apt-get autoremove -y \
    && apt-get purge -y curl netcat-traditional build-essential pkg-config cmake ninja-build python3-dev clang \
    && apt-get autoremove -y \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Tables du parseur flanker generees a la construction : sans cela il les ecrit dans site-packages a chaque demarrage.
RUN /code/.venv/bin/python -c "import compileall, os, flanker.addresslib._parser.parser as p; compileall.compile_dir(os.path.dirname(p.__file__), quiet=1)"

COPY --from=src /code /code

ENV PATH="/code/.venv/bin:$PATH"

RUN python -m compileall -q -j 0 -x '/code/(\.venv|static)/' /code

# Utilisateur sans droit : l'entrepot monte le code en lecture seule et le pod fixe runAsUser 65532.
RUN groupadd --gid 65532 simplelogin && useradd --uid 65532 --gid 65532 --no-create-home --shell /usr/sbin/nologin simplelogin

EXPOSE 7777
USER 65532:65532

ENTRYPOINT ["/code/scripts/docker-entrypoint.sh"]
CMD ["gunicorn","wsgi:app","-b","0.0.0.0:7777","-w","2","--timeout","15"]
