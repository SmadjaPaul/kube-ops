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

## Modèles et voix off (PLT-1083)

- Le Job `atelier-video-modele-v2` télécharge trois fichiers sur le volume `atelier-video-modeles` : la transcription (574 Mo) et la voix Kokoro (92 Mo et 28 Mo). Il lit `huggingface.co` seul. Chaque fichier a une révision figée et une empreinte SHA-256 (`init/modele.py`).
- Les deux dépôts de la voix (`OllmOne/Kokoro-82M-v1.0-ONNX`, `fastrtc/kokoro-onnx`) sont des copies tierces. L'empreinte est celle de `content_factory/voix.py`. Si un dépôt disparaît, les fichiers déjà sur le volume restent utilisables ; un volume neuf demande une autre source.
- Le Job se place sur le nœud de l'atelier en marche, car le volume est `ReadWriteOnce`.
- Les outils de voix off ne sont pas ouverts par la passerelle MCP dans ce changement.

## Image `27dadcd0b` : rendu mesuré, plans corrigeables sans paroles (PLT-1083)

- Mêmes modèles que `9763204d8` : le Job des modèles n'est pas rejoué.
- `previsualiser` et `exporter` renvoient `mesures` (durée, dimensions, piste audio, niveau moyen, muet), lues à chaque appel avec `ffprobe` et `ffmpeg` déjà dans l'image. Chaque outil a 120 s au plus ; une mesure impossible vaut `inconnue` et le rendu reste donné. La page web ne mesure pas. Ressources et délais du déploiement inchangés.
- Sous-titres d'une voix off posée avec cette image : les deux dernières lignes d'une phrase sont équilibrées.
- Montage sans paroles : `corriger` accepte `raccourcir`, `supprimer_plan` et `deplacer_plan`, et refuse de couper la voix off posée.
- Retour à `9763204d8` : `git revert` de la PR, sans autre étape ; le format des données ne change pas. La fusion et le retour redémarrent l'atelier : éviter la sauvegarde de 05:40 UTC.
- Contenu depuis `9763204d8` : un seul commit, `27dadcd` (content-factory#61, 14 fichiers : `atelier.py`, `correction.py`, `mcp_serveur.py`, `media.py`, `sous_titres_voix.py`, `web.py` de `content_factory/`, `docs/serveur-mcp.md`, `docs/voix-off.md`, 5 fichiers de `tests/`, `e2e-image-http.yml`). Aucun changement de dépendances, de `Dockerfile` ni de licences.
- Origine : dépôt public `SmadjaPaul/content-factory`, exécution de publication 51871148086, empreinte de l'index amd64 et arm64.
- Compatibilité, lue dans le diff : schéma de la base et schémas des montages, noms et paramètres des outils MCP, utilisateur, port, volumes et modèles inchangés. Changent : les descriptions de trois outils, leurs réponses (`mesures`) et `corriger` sans paroles.
- Preuves : CI de content-factory (51871148159) ; essai de déploiement 51873167135 sur la tête kube-ops `fdf0b89d` ; 21 essais de sauvegarde avec le code de `27dadcd`. NOT_TESTED sur le cluster : l'image, `mesures` sur une vraie vidéo, la correction sans paroles, l'essai de restauration.

## Image `9763204d8` : texte inventé retiré des sous-titres (PLT-1085)

- Mêmes modèles que `cad8a43c1` : le Job des modèles n'est pas rejoué. Le détecteur de voix et son modèle (885 Ko) sont dans l'image.
- Transcription : un texte est retiré seulement si aucune voix n'est détectée dans le morceau et si ce texte est typique d'une invention ou étiré de façon impossible. Le montage dit quel texte a été écarté.
- Détecteur en panne : aucun texte n'est retiré, l'atelier affiche « sous-titres non contrôlés ».
- Une production déjà montée garde ses sous-titres. Pour en profiter, créer une nouvelle production, importer la même vidéo et lancer `monter`. Si la vidéo n'a aucune parole, `monter` propose `sans_parole`.
- Import : attend jusqu'à 10 s si un travail lourd est en cours, puis refuse sans appel à Postmill.
- Retour à `cad8a43c1` : `git revert` de la PR. La base ne change pas de schéma et l'ancienne image ignore les champs ajoutés aux transcriptions ; une production transcrite avec la nouvelle image garde sa transcription filtrée, une nouvelle production la refait. La fusion et le retour redémarrent l'atelier : éviter la sauvegarde de 05:40 UTC.

## Image `cad8a43c1` : imports, exports et sous-titres corrigés (PLT-1083)

- Mêmes outils et mêmes modèles que `cbf0b1231` : le Job des modèles n'est pas rejoué.
- Imports : un seul copie à la fois. Un import peut attendre la fin d'un téléchargement depuis Postmill, 10 min au plus.
- Export fini puis montage corrigé : la version corrigée est rendue, plus l'ancienne.
- Retour à `cbf0b1231` : `git revert` de la PR, sans autre étape. La fusion et le retour redémarrent l'atelier : éviter la sauvegarde de 05:40 UTC.

## Image `cbf0b1231` : sous-titres de la voix off et limite des imports (PLT-1083)

- Mêmes outils et mêmes modèles que `7feb7251e` : le Job `atelier-video-modele-v2` reste sur son image et n'est pas rejoué.
- Imports : trois en cours au plus par accès. Un import est refusé s'il laisse moins de 2048 Mio libres sur le volume de 20 Gi (`CF_IMPORT_MARGE_MO`, valeur par défaut).
- Retour à `7feb7251e` : `git revert` de la PR, sans autre étape. Un montage avec des sous-titres de voix off n'est alors plus lisible : `previsualiser` et `exporter` le refusent. Sortie : `revenir_a` sur une version sans ces sous-titres.

## Retour à l'image précédente (`58dd9a9a`)

Ce retour ne demande pas les fichiers de voix et ne télécharge rien.

1. Faire un `git revert` de la fusion de la PR kube-ops#3059 : ancienne image, ancien script (transcription seule), ancienne ConfigMap `atelier-video-modele`. La ConfigMap `-v2` reste jusqu'à la fin de la synchronisation.
2. Dans la même PR, garder le bloc `affinity` de `modele-job.yaml` et nommer le Job `atelier-video-modele-v3`.
3. Le Job trouve le fichier de transcription déjà présent, avec la bonne empreinte. Il finit sans téléchargement. Les fichiers de voix restent sur le volume, sans usage.
4. La base et les montages s'ouvrent avec l'ancienne image. Exception : une version avec `voix_off` y est illisible (`champ inconnu: voix_off`). Sortie : `revenir_a` sur une version sans voix.

Avec un `git revert` seul (sans l'étape 2), le Job `v1` est recréé s'il a été retiré. Il ne télécharge rien non plus, mais il n'a pas de règle de placement : sur un autre nœud que l'atelier, il attend le volume `ReadWriteOnce` et la synchronisation ne finit pas. L'atelier reste alors sur la nouvelle image. Sortie : faire l'étape 2.
