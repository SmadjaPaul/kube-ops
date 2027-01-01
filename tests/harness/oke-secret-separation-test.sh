#!/usr/bin/env bash
# PLT-763 : une fuite côté OKE ne doit pas ouvrir le homelab. Toute clé Doppler lue par une application ACTIVE
# d'OKE et aussi par un manifeste du homelab est une valeur partagée : refusée, sauf exception justifiée ici.
# Statique : noms de clés seulement, lus dans Git. Les anciens overlays non réconciliés (hindsight, media) ne
# comptent pas ; les réactiver les fait entrer dans ce contrôle (Hindsight devra alors avoir sa propre clé R2).
# Usage : bash tests/harness/oke-secret-separation-test.sh [racine-du-dépôt]
set -euo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/../..}"

# clé = raison. Retirer la ligne dès que la clé n'est plus partagée.
exceptions='
R2_S3_ENDPOINT=adresse publique du service, pas un secret
APP_VAULTWARDEN_OIDC_CLIENT_SECRET=secret du seul client Vaultwarden, connu par nature des deux extrémités (Authentik et le coffre)
APP_SIMPLELOGIN_OIDC_CLIENT_SECRET=secret du seul client SimpleLogin, connu par nature des deux extrémités (Authentik et l application, PRD-236)
APP_GITHUB_ARC_ID=identifiant, pas un secret
APP_GITHUB_ARC_INSTALLATION_ID=identifiant, pas un secret
APP_GITHUB_ARC_PRIVATE_KEY=À FERMER : App administration en écriture sur sept dépôts ; App propre à OKE limitée à kube-ops (PLT-763)
ALERTMANAGER_NTFY_URL=accepté : lire ou publier des alertes, aucun accès au homelab
GRAFANA_CLOUD_PROMETHEUS_URL=adresse, pas un secret (le jeton d écriture est propre à OKE)
GRAFANA_CLOUD_PROMETHEUS_USERNAME=identifiant, pas un secret
GRAFANA_CLOUD_LOKI_URL=adresse, pas un secret
GRAFANA_CLOUD_LOKI_USERNAME=identifiant, pas un secret
'

keys() { # clés Doppler des ExternalSecret des fichiers lus sur stdin (un chemin par ligne)
  { grep -v '\.tmpl$' || true; } | while IFS= read -r f; do
    grep -q 'kind: ExternalSecret' "$f" || continue
    # data[].remoteRef.key et dataFrom[].extract.key, forme bloc ou forme {…}
    grep -vE '^[[:space:]]*#' "$f" | grep -oE '(^|[{,[:space:]])key:[[:space:]]*"?[A-Z][A-Z0-9_]+' | grep -oE '[A-Z][A-Z0-9_]+$' || true
  done | sort -u
}

appset=k8s/clusters/oracle-a1/argocd-root/infrastructure-applicationset.yaml
active=()
while IFS= read -r d; do active+=("$d"); done < <(grep -E '^[[:space:]]*- path: ' "$appset" | awk '{print $3}'
  find k8s/applications -name argocd-app.oracle-a1.yaml -exec dirname {} \;)
((${#active[@]} > 5)) || { echo "OKE_SECRET_SEPARATION=FAIL : liste des applications OKE illisible" >&2; exit 1; }

oke=$(find "${active[@]}" -name '*.y*ml' | keys)
# Homelab : tout le reste, sauf l'arbre d'OKE et les applications placées seulement sur OKE.
prune=()
for d in "${active[@]}"; do
  [[ -f "$d/argocd-app.yaml" ]] || prune+=(-not -path "$d/*")
done
homelab=$(find k8s -name '*.y*ml' -not -path 'k8s/clusters/oracle-a1/*' "${prune[@]}" | keys)
[[ -n "$oke" && -n "$homelab" ]] || { echo "OKE_SECRET_SEPARATION=FAIL : aucune clé lue" >&2; exit 1; }

shared=$(comm -12 <(echo "$oke") <(echo "$homelab"))
allowed=$(sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' <<<"$exceptions" | sort -u)
fails=0
while read -r k; do
  [[ -z "$k" ]] || { echo "FAIL $k : lue par OKE et par le homelab ; créer une valeur propre à OKE" >&2; fails=1; }
done < <(comm -23 <(echo "$shared") <(echo "$allowed"))
while read -r k; do
  [[ -z "$k" ]] || { echo "FAIL $k : exception périmée, à retirer de ce fichier" >&2; fails=1; }
done < <(comm -13 <(echo "$shared") <(echo "$allowed"))
((fails == 0)) || { echo "OKE_SECRET_SEPARATION=FAIL" >&2; exit 1; }
echo "clés OKE actives : $(wc -l <<<"$oke" | tr -d ' ') ; partagées et justifiées : $(wc -l <<<"$shared" | tr -d ' ')"
echo "OKE_SECRET_SEPARATION=PASS"
