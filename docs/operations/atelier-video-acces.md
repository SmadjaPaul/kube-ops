# Atelier vidéo : accès (PLT-1085)

## Ce que fait Paul (dans le Terminal, aucune valeur ne s'affiche)

1. Droit de lire l'image : dans GitHub, le jeton `APP_FACTORY_ARC_GHCR_READ_TOKEN` doit avoir `read:packages`, et son compte doit lire le paquet `content-factory`.
2. Aller dans le dépôt : `cd ~/Developer/agent/kube-ops`
3. Jeton de l'atelier, coller puis Entrée : `openssl rand -hex 32 | tr -d '\n' | bash scripts/doppler-safe.sh set APP_CONTENT_FACTORY_PAUL_TOKEN`
4. Clé Postmill : **d'abord** copier la ligne ci-dessous et la coller dans le Terminal, **sans appuyer sur Entrée**.
   `k=$(pbpaste); if [[ $k == pm_live_* ]]; then printf %s "$k" | bash scripts/doppler-safe.sh set APP_CONTENT_FACTORY_PAUL_POSTMILL_KEY; else echo "Pas une clé Postmill : rien n'est enregistré."; fi; unset k; printf '' | pbcopy`
5. **Ensuite** créer la clé dans Postmill, la copier, revenir au Terminal et appuyer sur Entrée. La réponse attendue finit par « défini ».
6. Après la PR de la route : dans Cloudflare Zero Trust, serveur MCP « Homelab (lecture) », lancer la synchronisation des outils.

## Ce que fait un agent

- Vérifier que le pod démarre. `ImagePullBackOff` : revenir au point 1.
- Déposer une vidéo : `cd ../homelab-infra && just kubectl cp <chemin absolu de la vidéo> atelier-video/<pod>:/donnees/depot/paul/`
- Ajouter une personne : ses deux clés, une ligne dans `init/acces.py`, ses volumes dans `deployment.yaml`, sa route.
