#!/usr/bin/env bash
# Installe le binaire officiel agentgateway (linux/amd64) pour le job CI `passerelle-mcp` (v1-contract.yaml).
# Epingle par version et sha256 (somme publiee avec la version). La version doit etre celle de l'image deployee :
# une montee de l'image impose de changer ici `version` et `sha256` dans la meme PR.
#   sommes : gh api repos/agentgateway/agentgateway/releases/tags/v<version> --jq '.assets[] | [.name, .digest] | @tsv'
# Usage : bash scripts/ci-install-agentgateway.sh <fichier de destination>
set -euo pipefail
version=1.8.1
sha256=69ed119d794b772eaeab84e7384043a8557c3b336c7a1988284ad682549bb191
dest=${1:?fichier de destination attendu}
deployment="$(dirname "${BASH_SOURCE[0]}")/../k8s/applications/platform/mcp-gateway/deployment.yaml"

grep -Fq "image: cr.agentgateway.dev/agentgateway:v${version}@" "$deployment" || {
  echo "ci-install-agentgateway: v${version} n'est pas la version deployee ; mettre a jour version et sha256" >&2
  exit 2
}
tmp=$(mktemp "${TMPDIR:-/tmp}/agentgateway.XXXXXX")
trap 'rm -f "$tmp"' EXIT
curl --retry 5 --retry-all-errors --retry-delay 2 --max-time 300 -fsSLo "$tmp" \
  "https://github.com/agentgateway/agentgateway/releases/download/v${version}/agentgateway-linux-amd64"
echo "${sha256}  ${tmp}" | shasum -a 256 -c --status || {
  echo "ci-install-agentgateway: sha256 different de la somme epinglee" >&2
  exit 2
}
install -m 0755 "$tmp" "$dest"
echo "agentgateway v${version} sha256=${sha256}"
