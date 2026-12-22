# syntax=docker/dockerfile:1.7
# Image dérivée : BookOrbit amont, inchangé, avec le seul binaire Node remplacé (26.13.1 -> 26.15.1).
# Même Alpine (3.24), même musl et même ABI (process.versions.modules = 147) que l'amont.
# RETRAIT : supprimer ce dossier et reprendre l'image amont dès qu'une version publiée embarque
# Node 26.15.1 ou plus. smoke-test.sh échoue avec IMAGE_DERIVEE_INUTILE quand c'est le cas.
FROM ghcr.io/bookorbit/bookorbit:3.9.0@sha256:79cd9c66c990a82944514e3e82d5be5987f21eda96cb37a378ed1484043716fc
ARG IMAGE_VERSION=3.9.0
ENV NODE_VERSION=26.15.1
COPY --from=node:26.15.1-alpine3.24@sha256:dd6f241b9c59c6b93629e3b597f4581a834bce342b9834a68cd6cb264abe113f /usr/local/bin/node /usr/local/bin/node
LABEL org.opencontainers.image.source="https://github.com/SmadjaPaul/kube-ops" \
      org.opencontainers.image.version="${IMAGE_VERSION}"
