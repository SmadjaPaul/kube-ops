# syntax=docker/dockerfile:1

# Highwater (CopilotKit, Elastic License 2.0) : suivi des coûts, usage interne seulement.
# Amont épinglé par commit, plus deux patchs : fournisseur de connexion OIDC générique (Authentik),
# car l'amont n'accepte que Google Workspace. Retirer le patch quand l'amont l'intègre.
FROM node:22.24.0-slim@sha256:c88745c2d38bc82ba20d2bdfdb18423b1d2b8968dbcfc6dbae140044ed14b31e AS build
ARG IMAGE_VERSION=0.12.2 # renovate: github-releases=CopilotKit/highwater
ARG UPSTREAM_COMMIT=fc8d2fd
RUN apt-get update && apt-get install -y --no-install-recommends git ca-certificates \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
WORKDIR /app
RUN git clone --branch "v${IMAGE_VERSION}" https://github.com/CopilotKit/highwater.git . \
    && test "$(git rev-parse --short=7 HEAD)" = "${UPSTREAM_COMMIT}"
COPY oidc-generic.patch /tmp/oidc-generic.patch
RUN git apply --check /tmp/oidc-generic.patch && git apply /tmp/oidc-generic.patch
# Connecteur Oracle Cloud (usage API, lecture seule) : absent de l'amont, à retirer quand il l'intègre.
COPY oracle-cloud.patch /tmp/oracle-cloud.patch
RUN git apply --check /tmp/oracle-cloud.patch && git apply /tmp/oracle-cloud.patch
RUN npm ci --ignore-scripts && npm run build

FROM node:22.24.0-slim@sha256:c88745c2d38bc82ba20d2bdfdb18423b1d2b8968dbcfc6dbae140044ed14b31e
WORKDIR /app
ENV NODE_ENV=production
COPY --from=build /app/dist ./dist
USER node
ENTRYPOINT ["node", "dist/highwater.mjs"]
CMD ["help"]
