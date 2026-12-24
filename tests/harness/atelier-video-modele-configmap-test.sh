#!/usr/bin/env bash
# PLT-1083 : la ConfigMap du script des modeles a un nom fixe. Un contenu change sous le meme nom
# remplace le script de l'atelier encore en marche, avant le Job. Contenu change = nouveau nom,
# ici et dans le Job (modele-job.yaml). Lecture seule.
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
