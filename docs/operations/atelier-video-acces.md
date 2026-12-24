# Atelier vidéo : accès (PLT-1085)

## Ce que fait Paul (dans le Terminal du Mac, aucune valeur ne s'affiche)

Les deux secrets vont dans le projet Doppler `cluster`, config `prd` : l'atelier les lit là (`externalsecret.yaml`, magasin `doppler-cluster`). La session Doppler du Mac doit être ouverte.

1. Jeton de l'atelier, coller puis Entrée : `cd ~/Developer/agent/kube-ops && openssl rand -hex 32 | tr -d '\n' | bash scripts/doppler-safe.sh set APP_CONTENT_FACTORY_PAUL_TOKEN -p cluster -c prd`
2. Clé Postmill : **d'abord** copier la ligne ci-dessous et la coller dans le Terminal, **sans appuyer sur Entrée**.
   `cd ~/Developer/agent/kube-ops && case "$(pbpaste)" in pm_live_*) pbpaste | tr -d '\n' | bash scripts/doppler-safe.sh set APP_CONTENT_FACTORY_PAUL_POSTMILL_KEY -p cluster -c prd && pbcopy </dev/null ;; *) echo "Pas une clé Postmill : rien n'est enregistré." ;; esac`
3. **Ensuite** créer la clé dans Postmill (Settings, Developers), la copier, revenir au Terminal et appuyer sur Entrée. La réponse attendue finit par « défini ».
4. Après la PR de la route : dans Cloudflare Zero Trust, ouvrir le serveur MCP « Homelab (lecture) » et lancer la synchronisation des outils.

## Ce que fait un agent

- Vérifier la présence des deux noms : `bash scripts/doppler-safe.sh has <nom> -p cluster -c prd`.
- Vérifier que le pod démarre. `ImagePullBackOff` : le jeton GitHub `APP_FACTORY_ARC_GHCR_READ_TOKEN` ne lit pas le paquet privé `content-factory` ; Paul doit alors lui donner `read:packages`.
- Déposer une vidéo : `cd ../homelab-infra && just kubectl cp <chemin absolu de la vidéo> atelier-video/<pod>:/donnees/depot/paul/`
- Ajouter une personne : ses deux clés, une ligne dans `init/acces.py`, ses volumes dans `deployment.yaml`, sa route.
