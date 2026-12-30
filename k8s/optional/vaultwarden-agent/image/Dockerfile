# PRD-231, lot A : image de l'adaptateur d'inventaire (lecture seule). Node 24+ et la CLI Bitwarden, rien d'autre.
# Construire depuis ce dossier : docker build -f image/Dockerfile . (contexte = k8s/optional/vaultwarden-agent).
# Non construite ni publiée : le condensé de l'image n'est pas posé dans ../deploiement/deployment.yaml.
FROM node:26.15.1-alpine@sha256:5f34ae846dc28d3666d2929d94301a3cf79ca946c36f467525ee869dfb171e33
RUN npm install --global --ignore-scripts @bitwarden/cli@2026.11.2 \
 && npm cache clean --force \
 && adduser -D -u 10001 agent
COPY inventaire.mjs /app/inventaire.mjs
USER 10001
WORKDIR /app
ENTRYPOINT ["node", "/app/inventaire.mjs"]
