# Code source du service Postmill (postmill.smadja.dev)

Ce service utilise [Postmill](https://github.com/postmill-ai/postmill-app), un logiciel libre sous
licence [AGPL-3.0](https://github.com/postmill-ai/postmill-app/blob/v2.0.0/LICENSE), avec les
changements listés ici. Tout le code est public : vous pouvez le lire, le télécharger et le reconstruire.

*This service runs Postmill v2.0.0 (AGPL-3.0) with the changes listed below. Sources are public.*

## Version amont exacte

- Version : **v2.0.0**, commit
  [`28dbf3bccfe7448d74ab8904d038b664fdd67379`](https://github.com/postmill-ai/postmill-app/tree/28dbf3bccfe7448d74ab8904d038b664fdd67379)
  ([étiquette v2.0.0](https://github.com/postmill-ai/postmill-app/tree/v2.0.0)).
- Image exécutée, publiée par l'amont :
  `ghcr.io/postmill-ai/postmill-app:v2.0.0@sha256:d74a2747b00c0419a7e413c95e0fec3a46e1bbd6803b551c68a5a4d1887c1705`

## Nos changements

Les fichiers ci-dessous sont ceux de la branche `main` de ce dépôt, que le déploiement applique.

| Fichier | Rôle | Dates | SHA-256 |
|---|---|---|---|
| [`patch-bluesky.cjs`](../k8s/applications/catalog/postmill/patch-bluesky.cjs) | Correctif du code de Postmill : connexion Bluesky et message d'erreur | 2026-12-24 (kube-ops#3006, #3088) | `f10fbb0e97a71912e00aa39c688df5ac14e79c0fb93873f2a07e2fb20fb47917` |
| [`patch-agent.cjs`](../k8s/applications/catalog/postmill/patch-agent.cjs) | Correctif du code de Postmill : appels d'outils de l'agent par le fournisseur « OpenAI Compatible » | 2026-12-26 (PLT-1084) | `497c0e174a5cf54ea3596a5404d046308b391058b8dfb1638a2c6fe7bab56269` |
| [`patch-images.cjs`](../k8s/applications/catalog/postmill/patch-images.cjs) | Correctif du code de Postmill : génération d'images par le fournisseur « OpenAI Compatible » | 2026-12-25 (PLT-1084) | `35f3c9ba1c699eebf186d700999dc94d2c9ad80a0d92b30689aa3104749553ac` |
| [`register-ai.cjs`](../k8s/applications/catalog/postmill/register-ai.cjs) | Script ajouté : enregistre un fournisseur de modèles et, s'il est absent, le modèle d'image par défaut dans la base au démarrage ; pose la clé de chaque personne déclarée dans l'espace où elle est seule, et retire celle qu'il a posée ailleurs | 2026-12-24 (kube-ops#3019), 2026-12-25 (PLT-1084), 2026-12-26 (PLT-1115) | `05e9ff89195626a09e743c6cdd19478484ff042ce3ef4a78791e20945e04e552` |
| [`nginx.conf`](../k8s/applications/catalog/postmill/nginx.conf) | Configuration nginx remplacée : cookie, deux routes fermées, lien « Code source » ajouté aux pages | 2026-12-23 à 2026-12-24 (kube-ops#2987, #3056, PLT-1089) | `d60982a782e065c9e8bfa0794b91e7c99f39cd48512618eb4c4548f168fed549` |

Fichiers et dossiers de l'image remplacés au démarrage
([`deployment.yaml`](../k8s/applications/catalog/postmill/deployment.yaml)) :

- `/app/apps/backend/dist/libraries/providers/bluesky/src/v1/social.adapter.js` : corrigé par `patch-bluesky.cjs`.
- `/app/apps/backend/dist/libraries/nestjs-libraries/src/integrations/integration.missing.scopes.js` : corrigé par `patch-bluesky.cjs`.
- `/app/apps/backend/dist/libraries/providers/openai-compatible/src/v1/metadata.js` : corrigé par `patch-images.cjs`.
- `/app/apps/backend/dist/libraries/providers/openai-compatible/src/v1/ai.adapter.js` : corrigé par `patch-agent.cjs`.
- `/app/docker/nginx.prod.conf` : notre `nginx.conf`.
- `/app/apps/frontend/.next` : copie inscriptible du dossier de l'image, sans changement de notre part.

Commandes de démarrage : `7c3b402139afedb9796d06034ed9785700eb0d86ca54830f22a731321dc5dd27`
(SHA-256 des lignes `command` et `args` de `deployment.yaml`, sans leur retrait). Elles lancent
`patch-bluesky.cjs`, `patch-images.cjs`, `patch-agent.cjs` et `register-ai.cjs` ; aucune autre ne modifie le code de Postmill.

## Reconstruire

1. Prendre le code amont et construire l'image (ou utiliser l'image publiée ci-dessus) :

   ```bash
   git clone --branch v2.0.0 https://github.com/postmill-ai/postmill-app.git
   docker build -f postmill-app/Dockerfile -t postmill-app:v2.0.0 postmill-app
   ```

2. Prendre nos fichiers : `git clone https://github.com/SmadjaPaul/kube-ops.git`.
3. Produire les quatre fichiers corrigés, depuis le dossier `kube-ops` (avec l'image construite, ou
   l'image publiée) :

   ```bash
   mkdir corrige && chmod 777 corrige
   dist=/app/apps/backend/dist/libraries
   docker run --rm --user 1000:1000 --entrypoint node \
     -v "$PWD/k8s/applications/catalog/postmill/patch-bluesky.cjs:/patch/patch-bluesky.cjs:ro" \
     -v "$PWD/corrige:/patched" postmill-app:v2.0.0 /patch/patch-bluesky.cjs \
     $dist/providers/bluesky/src/v1/social.adapter.js /patched/bluesky.js \
     $dist/nestjs-libraries/src/integrations/integration.missing.scopes.js /patched/scopes-filter.js
   docker run --rm --user 1000:1000 --entrypoint node \
     -v "$PWD/k8s/applications/catalog/postmill/patch-images.cjs:/patch/patch-images.cjs:ro" \
     -v "$PWD/corrige:/patched" postmill-app:v2.0.0 /patch/patch-images.cjs \
     $dist/providers/openai-compatible/src/v1/metadata.js /patched/openai-compatible-metadata.js
   docker run --rm --user 1000:1000 --entrypoint node \
     -v "$PWD/k8s/applications/catalog/postmill/patch-agent.cjs:/patch/patch-agent.cjs:ro" \
     -v "$PWD/corrige:/patched" postmill-app:v2.0.0 /patch/patch-agent.cjs \
     $dist/providers/openai-compatible/src/v1/ai.adapter.js /patched/openai-compatible-adapter.js
   ```

   Les lignes doivent dire `PATCH_BLUESKY=applique`, `PATCH_IMAGES=applique` et `PATCH_AGENT=applique`.
4. Lancer Postmill comme le décrit l'amont, en montant `corrige/bluesky.js`,
   `corrige/scopes-filter.js`, `corrige/openai-compatible-metadata.js`,
   `corrige/openai-compatible-adapter.js` et `nginx.conf` aux chemins listés plus haut.

Le correctif agit sur le JavaScript compilé de l'image. Le code TypeScript d'origine est dans le
dépôt amont, à la version ci-dessus.

## Tenir cette page à jour

À chaque montée de version de Postmill, ou changement d'un fichier du tableau, dans la **même PR** :

1. Mettre à jour la version, le commit (étiquette OCI `org.opencontainers.image.revision` de l'image)
   et la ligne de l'image.
2. Mettre à jour le tableau : un fichier par correctif, ses dates et son SHA-256
   (`shasum -a 256 <fichier>`). Retirer les correctifs supprimés.
3. Vérifier la liste des chemins remplacés et, si une commande de démarrage change, son SHA-256 (le
   test l'affiche).
4. Lancer `bash tests/harness/postmill-code-source-test.sh`.

Ce test échoue en CI si la version, un fichier du tableau ou un chemin remplacé change sans cette page.
