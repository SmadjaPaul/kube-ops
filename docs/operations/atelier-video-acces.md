# Atelier vidéo : accès (PLT-1085)

Les commandes se lancent à la racine de kube-ops. Aucune valeur ne s'affiche.

1. Jeton de Paul : `openssl rand -hex 32 | tr -d '\n' | bash scripts/doppler-safe.sh set APP_CONTENT_FACTORY_PAUL_TOKEN`
2. Dans Postmill, créer la clé d'API de Paul et la copier.
3. Clé : `pbpaste | tr -d '\n' | bash scripts/doppler-safe.sh set APP_CONTENT_FACTORY_PAUL_POSTMILL_KEY`, puis vider le presse-papiers.
4. Publier l'image (workflow de content-factory), mettre son tag et son digest dans `deployment.yaml`, puis fusionner.
5. Déposer une vidéo : `kubectl cp <video> atelier-video/<pod>:/donnees/depot/paul/`.
6. Autre personne : ses deux clés, une ligne dans `init/acces.py`, son volume dans `deployment.yaml`, sa route.
