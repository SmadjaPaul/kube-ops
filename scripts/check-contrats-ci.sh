#!/usr/bin/env bash
# PLT-1036 : contrats du job CI `contrats` (.github/workflows/v1-contract.yaml), joués en parallèle dans ce job
# par scripts/run-checks-parallel.mjs : un seul échec (ou un outil absent, code 2) rend le job rouge.
# Une ligne « bash <chemin> » par test, les plus longs d'abord ; tests/harness/harness-test-registration-test.sh lit ces lignes.
# Usage : bash scripts/check-contrats-ci.sh   (demande kustomize, helm, yq, promtool et Docker)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

list="$(mktemp)"
trap 'rm -f "$list"' EXIT
sed 's/^bash //' >"$list" <<'LIST'
bash tests/harness/argo-app-descriptors-contract-test.sh
bash tests/harness/oke-offsite-database-contract-test.sh
bash tests/harness/vaultwarden-contract-test.sh
bash tests/harness/ci-writes-promtool-test.sh
bash tests/harness/guide-apps-state-promtool-test.sh
bash tests/harness/hubble-certs-expiry-promtool-test.sh
bash tests/harness/plt-995-alert-noise-promtool-test.sh
# Watchdog, puis Velero, Kyverno, jeton Home Assistant, Orilue et Authentik (enchaînés par ce test).
bash tests/harness/alertmanager-watchdog-promtool-test.sh
# PLT-1004 : Docker ou l'image PostgreSQL absents = échec, jamais un saut.
bash tests/harness/orilue-pipeline-pg-e2e-test.sh
bash tests/harness/oke-capacity-contract-test.sh
# PLT-1084 : la route image sur la vraie passerelle. Docker ou l'image absents = échec, jamais un saut.
bash tests/harness/agentgateway-image-route-test.sh
bash tests/harness/agentgateway-personne-test.sh
# Images OKE linux/arm64 : le contrat du contrôle, puis les vraies images.
bash tests/harness/oke-images-arm64-contract-test.sh
bash scripts/check-oke-images-arm64.sh
bash tests/harness/arc-gitops-contract-test.sh
bash tests/harness/agent-sandbox-leader-contract-test.sh
bash tests/harness/authentik-log-level-contract-test.sh
bash tests/harness/longhorn-offsite-pvc-contract-test.sh
bash tests/harness/d-recovery-contract-test.sh
bash tests/harness/authentik-human-users-contract-test.sh
bash tests/harness/authentik-accueil-email-contract-test.sh
bash tests/harness/authentik-accueil-parcours-contract-test.sh
bash tests/harness/authentik-friends-contract-test.sh
bash tests/harness/authentik-populations-contract-test.sh
bash tests/agent-guard/agent-operator-identity-test.sh
bash tests/harness/argo-project-namespaces-contract-test.sh
# PRD-98 : parsers.py de la version Music Assistant deployee (reseau) sans api_key dans les url.
bash tests/harness/ma-api-key-leak-test.sh
bash tests/harness/controller-leases-contract-test.sh
# PLT-1113 : chaque application du guide a sa sonde, sur le bon Service et le bon port.
bash tests/harness/guide-probes-test.sh
# Composant de copie SQLite cohérente (Mealie, Trilium) : scripts et rendu.
bash tests/harness/sqlite-copie-commune-test.sh
LIST
node scripts/run-checks-parallel.mjs --bash-list "$list"
