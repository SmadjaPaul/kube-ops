# syntax=docker/dockerfile:1

# Highwater (CopilotKit, Elastic License 2.0) : suivi des coûts, usage interne seulement.
# Amont épinglé par commit, plus un seul patch : fournisseur de connexion OIDC générique (Authentik),
# car l'amont n'accepte que Google Workspace. Retirer le patch quand l'amont l'intègre.
FROM node:22-slim AS build
ARG IMAGE_VERSION=0.12.2 # renovate: github-releases=CopilotKit/highwater
ARG UPSTREAM_COMMIT=fc8d2fd
RUN apt-get update && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
RUN git clone --branch "v${IMAGE_VERSION}" https://github.com/CopilotKit/highwater.git . \
    && git rev-parse HEAD | grep -q "^${UPSTREAM_COMMIT}"
COPY oidc-generic.patch /tmp/oidc-generic.patch
RUN git apply --check /tmp/oidc-generic.patch && git apply /tmp/oidc-generic.patch
RUN npm ci --ignore-scripts && npm run build

FROM node:22-slim
WORKDIR /app
ENV NODE_ENV=production
COPY --from=build /app/dist ./dist
USER node
ENTRYPOINT ["node", "dist/highwater.mjs"]
CMD ["help"]
