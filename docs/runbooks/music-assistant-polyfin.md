# Music Assistant et Polyfin : diagnostic « No playable items found » (PRD-77)

**Conclusion** : « No playable items found » vient presque toujours d'un titre `available=false` dans Music Assistant (MA 2.10.8) parce que Polyfin renvoie `CanDownload=false` pour l'audio. La cause amont est corrigée depuis Polyfin 0.89.2 et le patch local qui la contournait est retiré (PRD-97) : la seule cause restante est une version de Polyfin antérieure à 0.89.2. Si le titre est disponible et que la lecture échoue, la cause suivante est le réseau (Cilium, hôtes du CDN TorBox). Chaîne prouvée de bout en bout : Home Assistant, Music Assistant, Polyfin, Sonos Salon et Bureau (RUNTIME : `play_media` 200, état `playing` ; USER : Paul entend).

Réconciliation, jeton et `--sync` : [music-assistant-reconcile.md](music-assistant-reconcile.md). Politiques Cilium : `.agents/skills/cilium-hubble`.

## Diagnostic pas à pas

Lecture seule d'abord. Ne jamais afficher un jeton ni `apiKey`.

1. **Statut du fournisseur Jellyfin.** `config/providers` (jeton `svc-ma-reconcile`) : le fournisseur doit être `loaded` sans `last_error`. Sinon, mot de passe de `svc-music-assistant` ou URL Polyfin : voir le runbook de réconciliation.
2. **Disponibilité du titre.** `music/item_by_uri` avec l'URI du titre (`jellyfin://track/<id>`) : lire `provider_mappings[].available`. `false` = cause (a) ci-dessous. `music/tracks/count` à 0 après une synchro confirme.
3. **Journaux MA**, avec masquage de `apiKey` (les URL de flux Jellyfin la portent) :
   ```bash
   bash scripts/kubectl-ro.sh logs -n music-assistant deploy/music-assistant --since=15m \
     | sed -E 's/(api_?[kK]ey=)[^&" ]+/\1***/g'
   ```
   Chercher `No playable items found`, une erreur ffmpeg ou un délai sur l'hôte `*.tb-cdn.st`.
4. **Pertes Cilium** par destination FQDN (PLT-411, lecture seule) : `hubble_drop_total{source_namespace="music-assistant",source_workload="music-assistant"}`, regrouper par `destination` et `reason` (requête encodée passée à `kubectl-ro.sh get --raw`, voir `.agents/skills/cilium-hubble`). Une destination `nexus-NNN.<région>.tb-cdn.st` avec `POLICY_DENIED` = règle `toFQDNs` insuffisante.
5. **Relancer une synchro** (exige `library.manage`, donc par le CronJob, jamais depuis un jeton non administrateur) :
   ```bash
   bash scripts/kubectl-rw.sh run-cronjob music-assistant cronjob/ma-sync
   bash scripts/kubectl-ro.sh logs -n music-assistant job/ma-sync-manual-<horodatage>
   ```
   Sortie attendue : `music/tracks/count` supérieur à 0 après la synchro.

## Causes connues

| Cause | Signe | Correctif |
|---|---|---|
| Polyfin met `CanDownload=false` pour l'audio ; MA lit ce champ comme `available` | `available=false`, 0 titre, « No playable items found » | Corrigé en amont (Polyfin ≥ 0.89.2) ; plus de patch local (PRD-97). Voir la section suivante |
| Cilium : `*` ne franchit pas un point dans `toFQDNs` ; le CDN TorBox a des hôtes à deux labels | `POLICY_DENIED` vers `nexus-NNN.<région>.tb-cdn.st` | `matchPattern: "**.tb-cdn.st"` dans `networkpolicy.yaml` (kube-ops#1981, #1986) |
| Fournisseur Jellyfin de MA en `auth_required`, invisible au plan | plan vide, fournisseur en erreur | Le réconciliateur renvoie les secrets d'un fournisseur en erreur (kube-ops#1971) |
| Salon et Bureau groupés côté Sonos | lecture sur une seule enceinte | `media_player.unjoin` ; état d'exécution, pas Git |

## Contournement `CanDownload` : retiré (PRD-97)

- La cause amont est corrigée : [moodiness/polyfin#1504](https://github.com/moodiness/polyfin/issues/1504) est fermé (24/11/2026) et le correctif `6924a46` (« tell apps that tracks can be downloaded ») est livré depuis **Polyfin 0.89.2** : un track audio est `CanDownload=true` pour un utilisateur qui a le droit de télécharger.
- Music Assistant n'a pas été corrigé : les versions 2.10.8, 2.10.14 et 2.11.0b12 lisent toujours `available = jellyfin_track[ITEM_KEY_CAN_DOWNLOAD]` (`providers/jellyfin/parsers.py`). C'est donc Polyfin qui devait être corrigé, pas MA.
- Le patch local de kube-ops#1977 (`parsers.py` complet patché, monté en `subPath` sur le paquet jellyfin de MA via la ConfigMap `ma-jellyfin-parsers-patch`) est retiré de kube-ops (PRD-97) : plus de dossier `patches/`, plus de `configMapGenerator`, plus de volume ni de montage `subPath`, plus d'annotation Reloader, plus de garde `tests/harness/ma-jellyfin-patch-test.sh` (elle cassait la CI à chaque bump d'image MA).
- Contrat qui tient la place de la garde : `tests/harness/ma-no-local-patch-test.sh` (absence de contournement, avec deux fixtures négatives). Il ne dépend pas de la version de MA : un bump d'image ne le casse plus.
- Prérequis runtime : **Polyfin ≥ 0.89.2 doit être déployé** avant que la lecture ne revienne. L'image épinglée est encore 0.85.0 ; son bump passe par l'admission T2 `.github/polyfin/` (chemin réservé, décision d'opérateur) et par la sauvegarde CNPG préalable décrite dans `k8s/applications/media/polyfin/README.md`. Tant que ce bump n'est pas mergé, `CanDownload` reste `false` et la bibliothèque de MA reste vide : c'est la seule cause restante de « No playable items found ».
- Contrôle après déploiement : `music/tracks/count` supérieur à 0 après `ma-sync`, puis une recherche et une lecture d'un titre Polyfin sur Salon et Bureau.

## Entrée Home Assistant `music_assistant`

L'intégration ne se crée pas par OpenTofu : son flux de configuration a une étape `auth` externe. Procédure retenue (homelab-infra#791) :

1. Créer l'entrée par l'API du flux de HA avec `{"code": <jeton MA>}` (jeton `svc-home-assistant`, jamais affiché).
2. L'importer dans l'état OpenTofu (`homeassistant_integration.music_assistant`) ; la ressource porte `ignore_changes` sur `steps`.
3. HA stocke ensuite son propre jeton MA : la rotation du jeton Doppler ne change pas l'entrée existante.

Vérification : `ha.py` en lecture (entrées de configuration, `media_player.*` de MA présents) puis un `play_media` sur Salon.

## Suivi long terme

Passer à MA 2.11 stable (fuite d'`api_key` dans les journaux corrigée) ; le patch `CanDownload` est retiré (PRD-97), il ne reste que le bump de Polyfin vers 0.89.2 ou plus (voir la section précédente).
