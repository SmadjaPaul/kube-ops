#!/usr/bin/env bash
# PLT-1083 : la ConfigMap du script des modeles a un nom fixe. Un contenu change sous le meme nom
# remplace le script de l'atelier encore en marche, avant le Job. Contenu change = nouveau nom,
# ici et dans le Job (modele-job.yaml). Lecture seule.
# La sortie reseau du rendu est aussi figee : un nom, un port ou une regle en plus echoue.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
app=k8s/applications/catalog/atelier-video
attendu="atelier-video-modele-v2 1a4d1aab095a55ae7ab8da2ca5c2cc4d46585ad2be8311bc411f47bd6c488c99"
nom=$(sed -n 's/^  - name: \(atelier-video-modele[a-z0-9-]*\)$/\1/p' "$app/kustomization.yaml")
somme=$({ sha256sum "$app/init/modele.py" 2>/dev/null || shasum -a 256 "$app/init/modele.py"; } | cut -d' ' -f1)
fail() { echo "ATELIER_MODELE_CONFIGMAP=FAIL $*" >&2; exit 1; }
[ "$nom $somme" = "$attendu" ] ||
  fail "obtenu '$nom $somme'. init/modele.py change : renommer la ConfigMap et le Job, puis mettre ce couple a jour."
for f in deployment.yaml modele-job.yaml; do
  grep -qF "configMap: {name: $nom}" "$app/$f" || fail "$f ne monte pas $nom"
done
echo "ATELIER_MODELE_CONFIGMAP=PASS"

# Sortie de l'atelier et du Job du modele, telle que rendue. L'elargir demande un accord explicite,
# puis cette liste. Sont figes : les politiques reseau du rendu (aucune autre), leurs champs racine
# (un `specs` est refuse) et, hors entree, tout leur `spec`.
fail() { echo "ATELIER_SORTIE=FAIL $*" >&2; exit 1; }
rendu=$(kubectl kustomize "$app")
obtenu=$(yq -o=json -I=0 '.' <<<"$rendu" | jq -Ssc '[.[] | select(.kind | test("NetworkPolicy$|^List$")) |
  {genre: .kind, nom: .metadata.name, champs: keys, spec: (.spec | if . then del(.ingress) else . end)}] | sort_by(.genre, .nom)')
attendu=$(jq -Sc . <<'JSON'
[
 {"genre": "CiliumNetworkPolicy", "nom": "atelier-video",
  "champs": ["apiVersion", "kind", "metadata", "spec"],
  "spec": {
   "endpointSelector": {"matchLabels": {"app.kubernetes.io/name": "atelier-video"}},
   "egress": [
    {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}],
     "toPorts": [{"ports": [{"port": "53", "protocol": "UDP"}, {"port": "53", "protocol": "TCP"}],
                  "rules": {"dns": [{"matchName": "postmill.smadja.dev"}, {"matchName": "postmill-media.smadja.dev"}]}}]},
    {"toCIDRSet": [{"cidr": "10.0.20.192/32"}], "toPorts": [{"ports": [{"port": "443", "protocol": "TCP"}]}]},
    {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "postmill", "app.kubernetes.io/name": "postmill"}}],
     "toPorts": [{"ports": [{"port": "5000", "protocol": "TCP"}]}]},
    {"toFQDNs": [{"matchName": "postmill-media.smadja.dev"}],
     "toPorts": [{"ports": [{"port": "443", "protocol": "TCP"}], "serverNames": ["postmill-media.smadja.dev"]}]}
   ]}},
 {"genre": "CiliumNetworkPolicy", "nom": "atelier-video-modele",
  "champs": ["apiVersion", "kind", "metadata", "spec"],
  "spec": {
   "endpointSelector": {"matchLabels": {"app.kubernetes.io/name": "atelier-video-modele"}},
   "enableDefaultDeny": {"ingress": true, "egress": true},
   "egress": [
    {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}],
     "toPorts": [{"ports": [{"port": "53", "protocol": "UDP"}, {"port": "53", "protocol": "TCP"}],
                  "rules": {"dns": [{"matchName": "huggingface.co"}, {"matchPattern": "*.aws.cdn.hf.co"},
                                    {"matchPattern": "*.gcp.cdn.hf.co"}]}}]},
    {"toFQDNs": [{"matchName": "huggingface.co"}, {"matchPattern": "*.aws.cdn.hf.co"}, {"matchPattern": "*.gcp.cdn.hf.co"}],
     "toPorts": [{"ports": [{"port": "443", "protocol": "TCP"}]}]}
   ]}}
]
JSON
)
[ "$obtenu" = "$attendu" ] || fail "politiques reseau differentes : $obtenu"
medias=$(yq -r 'select(.kind == "Deployment") | .spec.template.spec.containers[].env[] | select(.name == "CF_POSTMILL_MEDIAS") | .value' <<<"$rendu")
[ "$medias" = https://postmill-media.smadja.dev ] || fail "CF_POSTMILL_MEDIAS : '$medias'"
echo "ATELIER_SORTIE=PASS"
