# Music Assistant et Polyfin : diagnostic « No playable items found » (PRD-77)

**Conclusion** : « No playable items found » vient presque toujours d'un titre `available=false` dans Music Assistant (MA 2.11.1) ; c'est le cas si Polyfin renvoie `CanDownload=false` pour l'audio (droit du compte, version antérieure à v0.89.2, flux HLS/DASH). Music Assistant lit ce champ comme disponibilité ; aucun fichier de MA n'est remplacé (ancien patch retiré, PRD-97). Si le titre est disponible et que la lecture échoue, la cause suivante est le réseau (Cilium, hôtes du CDN TorBox). Chaîne prouvée de bout en bout **sur la version précédente (2.10.8)** : Home Assistant, Music Assistant, Polyfin, Sonos Salon et Bureau (RUNTIME : `play_media` 200, état `playing` ; USER : Paul entend) ; cette preuve n'est pas rejouée sur 2.11.1, elle est à établir après le bump (PR PRD-98).

Réconciliation, jeton et `--sync` : [music-assistant-reconcile.md](music-assistant-reconcile.md). Politiques Cilium : `.agents/skills/cilium-hubble`.

## Diagnostic pas à pas

Lecture seule d'abord. Ne jamais afficher un jeton ni `apiKey`.

1. **Statut du fournisseur Jellyfin.** `config/providers` (jeton `svc-ma-reconcile`) : le fournisseur doit être `loaded` sans `last_error`. Sinon, mot de passe de `svc-music-assistant` ou URL Polyfin : voir le runbook de réconciliation.
2. **Disponibilité du titre.** `music/item_by_uri` avec l'URI du titre (`jellyfin://track/<id>`) : lire `provider_mappings[].available` du mapping Polyfin/Jellyfin attendu. `false` = cause (a) ci-dessous. Un compteur global à zéro ne prouve rien (PRD-97) : il restait à 0 avec l'ancien patch comme sans lui. Diagnostic déterministe : section « Preuve de disponibilité d'un titre (PRD-158) ».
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
   Sortie attendue : la tâche se termine sans échec. Le compteur global affiché par le job n'est pas une preuve : reprendre l'étape 2.

## Causes connues

| Cause | Signe | Correctif |
|---|---|---|
| Polyfin met `CanDownload=false` pour l'audio ; MA lit ce champ comme `available` | `available=false` sur le mapping attendu, bibliothèque vide, « No playable items found » | Vérifier le droit « Can download » du compte `svc-music-assistant` (homelab-infra, racine `polyfin`) et la version de Polyfin (corrigé depuis v0.89.2, moodiness/polyfin#1504). Voir « Disponibilité sans patch » |
| Cilium : `*` ne franchit pas un point dans `toFQDNs` ; le CDN TorBox a des hôtes à deux labels | `POLICY_DENIED` vers `nexus-NNN.<région>.tb-cdn.st` | `matchPattern: "**.tb-cdn.st"` dans `networkpolicy.yaml` (kube-ops#1981, #1986) |
| Fournisseur Jellyfin de MA en `auth_required`, invisible au plan | plan vide, fournisseur en erreur | `ma-reconcile-resync` ([procédure](music-assistant-reconcile.md#changement-du-mot-de-passe-polyfin-plt-1001)). Le renvoi automatique de kube-ops#1971 passe par `config/providers/save`, sans effet sur `jellyfin` en 2.11.1 |
| Salon et Bureau groupés côté Sonos | lecture sur une seule enceinte | `media_player.unjoin` ; état d'exécution, pas Git |

## Preuve de disponibilité d'un titre (PRD-158)

Le mapping attendu doit avoir `available` et l'identifiant exact `providers[].expected_instance_id` de `reconcile/desired.json` ; ce champ vaut `null`, donc aucun verdict avant qualification. Lecture de `config/providers` et `music/item_by_uri` sans audio ; sortie sans URI, `item_id`, URL de flux ni code HTTP.

```bash
read -rs MA_TOKEN && export MA_TOKEN && python3 -I scripts/ma-polyfin-availability.py --url https://music.smadja.dev --uri jellyfin://track/<id> --instance <id-exact-de-desired.json> --token-env MA_TOKEN; unset MA_TOKEN
```

- `AVAILABLE` : instance attendue, `available=true` ; `UNAVAILABLE` : `available=false` (cause a, `CanDownload=false`).
- `ABSENT` : aucun mapping attendu ; `AMBIGUOUS` : instance/mapping non identifié ou `available` absent.
- `API_KEY_LEAK` : un mapping de l'instance attendue porte `api_key`/`apiKey` dans son URL (PRD-98). Ce verdict passe **avant** l'état du fournisseur : une erreur de chargement, un statut non prouvé ou un fournisseur absent ne masquent pas une fuite.
- `PROVIDER_NOT_LOADED` : instance absente/statut non prouvé ; `ACCESS_DENIED` : 401/403 ; `ERROR` : appel ou document illisible.
Codes : 0 `AVAILABLE`, 1 `UNAVAILABLE`/`ABSENT`/`AMBIGUOUS`/`API_KEY_LEAK`, 2 sinon. Live : HTTPS vers l'hôte canonique, port 443, sans userinfo, source Git canonique, arrêt sur 401/403 et aucune redirection vers un autre hôte. Live `BLOCKED` pour `agent-operator` (Secret `ma-reconcile-token`). CI : `tests/harness/ma-polyfin-availability-test.sh`.

## Preuve des flux vers les enceintes (PRD-125)

Chromecast et Android TV : Music Assistant parle le protocole Cast aux enceintes du VLAN Media
(10.0.35.0/24) sur les ports de contrôle 8008, 8009 et 8443. Ces flux sortent du pod vers une IP
hors cluster : ils sont SNATés par le nœud si le CIDR des pods n'est pas routé vers le VLAN Media
(prémisse que le script ne vérifie pas). La preuve se fait sur Hubble, en lecture seule :

```bash
bash scripts/ma-speaker-flow-proof.sh
```

Enceintes : `reconcile/desired.json` (fournisseur `chromecast`) ; CIDR et ports admis : `networkpolicy.yaml`.

| Ligne | Signification |
|---|---|
| `ma-speaker-policy PASS` | l'enceinte et les ports de contrôle sont admis en sortie par la politique |
| `ma-speaker-control PASS` | au moins un flux FORWARDED vers l'enceinte, sur un port de contrôle |
| `ma-speaker-drops PASS` | aucun flux DROPPED vers l'enceinte (POLICY_DENIED) |
| `ma-speaker-return PASS` | l'enceinte a répondu vers le namespace : un flux de retour est observé, mais l'adresse source vue par l'enceinte n'est pas comparée (le SNAT n'est pas prouvé) |
| `MA_SPEAKER_PROOF=PASS\|FAIL\|BLOCKED` | verdict global, code de retour 0, 1 ou 2 |

`BLOCKED` n'est pas un échec : aucun flux observé (personne n'a joué de piste pendant la fenêtre
Hubble) — jouer une piste sur l'enceinte Chromecast, puis relancer. `FAIL` = la politique refuse
(`POLICY_DENIED`) : corriger `networkpolicy.yaml` avant de rejouer. Le CLI `hubble` est requis en
local, sinon `kubectl-ro.sh` sort en 2 et la preuve reste BLOCKED. Une sortie Hubble illisible
(format `compact`) reste BLOCKED : elle ne prouve ni flux ni refus.

Garde : `tests/harness/ma-speaker-flow-proof-test.sh`.

## Constats réseau hors périmètre (PRD-101)

Conclusion (05/12/2026, preuve STATIC) : les deux constats restent **NOT_PROVEN**. La décision sur
les pochettes Spotify et toute modification de la politique Cilium attendent un constat Hubble
actualisé ; la politique de MA reste inchangée (aucune admission `scdn.co`). Aucun des deux
constats n'affecte la lecture Sonos.

| Constat (Hubble, 24/11/2026) | Cause | Classement | Preuve |
|---|---|---|---|
| 249 rejets `POLICY_DENIED` de MA vers `i.scdn.co` (pochettes Spotify) | non établie : l'observation du 24/11/2026 est historique, sans constat actualisé ; la liste `toFQDNs` des métadonnées ne couvre pas le CDN Spotify | **NOT_PROVEN** : décision en attente d'un constat récent ; aucune admission `scdn.co` dans la politique | STATIC (Git) |
| SYN de MA vers `10.0.35.241:8443` sans réponse (Android TV du salon, PLT-413) | non établie : service absent sur l'appareil, pare-feu UniFi ou appairage Cast ; le port 8443 est déjà admis par la règle de contrôle Cast (PRD-125) : un SYN sans réponse n'est pas un refus Cilium | **NOT_PROVEN** : ports de contrôle Cast inchangés (8008, 8009, 8443), aucun élargissement | STATIC (Git) |

Décision en attente d'un constat récent, pour le premier constat :

1. Reprendre une observation Hubble des rejets de MA vers `i.scdn.co` : le constat du 24/11/2026 a
   plus de dix jours. Sans constat actualisé, ni admission ni désactivation n'est justifiée.
2. Ensuite, deux voies exclusives, aucune retenue ici :
   - afficher les pochettes Spotify : une règle `toFQDNs` `matchPattern: "**.scdn.co"` en HTTPS
     seul (`*` seul ne franchit pas un point, `**` le franchit — kube-ops#1986) ;
   - ne pas les afficher : désactiver le fournisseur Spotify ou la métadonnée de pochette dans MA.

Tant que ce choix n'est pas fait, la politique de MA ne comporte aucune admission `scdn.co` et le
constat reste NOT_PROVEN.

Second constat : la mesure Hubble du flux vers `10.0.35.241:8443` et la règle UniFi « MA vers
Media » relèvent de homelab-infra (PRD-88, PLT-418) ; sans réponse de l'appareil, aucune ouverture
de la politique Cilium n'est justifiée. Les ports de contrôle Cast admis vers `10.0.35.0/24`
(8008, 8009, 8443, 1400, 1443) restent inchangés.

Preuve runtime restante, dans cet ordre (niveau RUNTIME) :

```bash
# Constat actualisé des rejets de MA, avant toute décision.
bash scripts/kubectl-ro.sh hubble observe --namespace music-assistant --verdict DROPPED --last 1000
```

ou la série `hubble_drop_total{source_namespace="music-assistant",source_workload="music-assistant"}`
regroupée par `destination` et `reason` (PLT-411, `.agents/skills/cilium-hubble`).

1. **Avant toute décision** : ce constat actualisé est la pièce manquante ; sans lui, le constat
   reste NOT_PROVEN et la politique reste inchangée.
2. **Après décision, merge et autorisation** : plus de ligne `i.scdn.co` en `POLICY_DENIED` sur 48 h.

Garde : `tests/harness/ma-spotify-covers-policy-contract-test.sh`.

## Disponibilité sans patch (`CanDownload`)

MA 2.11.1 rend `available` égal au `CanDownload` de Polyfin. Depuis Polyfin v0.89.2 (moodiness/polyfin#1504), ce champ vaut `true` pour l'audio si le compte a le droit « Can download » et si la version connue du titre est téléchargeable. Un titre dont le flux connu est HLS ou DASH reste à `false`.

- Constat du 25/12/2026, avant le retrait du patch, avec le compte `svc-music-assistant`, sans audio : liste audio 17 titres `true` sur 17 (17 relus un par un) ; recherche 87 titres `true` sur 87 (20 relus un par un). Aucun `false`. Ce constat ne couvre pas les titres hors de cet échantillon.
- Après le retrait : `scripts/ma-polyfin-availability.py` sur un titre réel attend `AVAILABLE`, puis une lecture sur enceinte. MA garde un titre en cache 15 minutes : attendre ce délai ou prendre un titre jamais consulté.
- `UNAVAILABLE` : lire `CanDownload` du titre dans Polyfin et le droit du compte. Retour arrière : `git revert` du commit de retrait, PR, synchro Argo (le montage revient, le pod redémarre, aucune donnée à restaurer).

## Fuite de la clé Polyfin (`api_key`)

L'API de MA rendait la clé d'accès du compte `svc-music-assistant` dans `provider_mappings[].url` : l'URL de flux du titre portait le paramètre `api_key`. MA 2.11.1 ne l'écrit plus (le mapping porte l'URL de fiche, le jeton est centralisé dans `set_api_key()`), **mais les lignes déjà stockées par 2.10.x dans `library.db` restent en place** (voir « Lignes déjà stockées »). Corriger l'écriture **n'annule pas l'exposition passée** : la clé reste valide et opérante tant qu'elle n'est pas renouvelée. Le renouvellement est le contrôle qui ferme cette exposition ; il est qualifié séparément ci-dessous, et ce n'est pas une protection déjà acquise.

- Version minimale : `tests/harness/ma-stable-version-contract-test.sh` refuse toute version stable inférieure à 2.11.1 et refuse toute pré-version.
- Code en service : `tests/harness/ma-api-key-leak-test.sh` télécharge `parsers.py` au tag amont de la version lue dans `deployment.yaml`, refuse tout montage sous `/app`, puis exécute l'expression `url=` et `set_api_key()`, avec la forme 2.10.8 en témoin négatif (preuve STATIC, job CI `contrats`).
- Lecture contrôlée (la valeur n'est jamais copiée) : `scripts/ma-polyfin-availability.py --url https://music.smadja.dev --uri <uri> --instance <instance>` rend `MA_POLYFIN_AVAILABILITY=API_KEY_LEAK reason=api_key_dans_provider_mapping` si une URL de mapping porte encore `api_key`/`apiKey`, sinon `AVAILABLE` ou `UNAVAILABLE`. La fuite est lue sur le mapping, avant l'état du fournisseur : une erreur de chargement du fournisseur ne peut pas la masquer. Sortie non nulle : fuite ou titre indisponible.
- Lignes déjà stockées (lecture du code amont au tag `2.11.1`, STATIC, non observé sur l'instance) : la synchro ne réécrit un titre existant que si le mapping diffère sur la disponibilité, `in_library` ou `is_unique`, si la date d'ajout change, ou si l'album ou l'artiste manque (`models/music_provider.py`, `_library_item_needs_update`) ; l'URL n'est pas comparée, le fournisseur Jellyfin ne donne pas de date d'ajout et aucune migration ne nettoie ces URL. Après le bump, contrôler un titre **synchronisé avant le bump** avec la lecture contrôlée. Si elle rend `API_KEY_LEAK` : `music/refresh_item` réécrit les mappings de ce titre ; pour toute la bibliothèque, supprimer puis recréer l'instance Jellyfin (réconciliateur `apply`, puis `ma-sync`) : on s'attend à ce que cela retire ses titres de la bibliothèque MA et que `ma-sync` les repeuple (STATIC, non rejoué : à constater sur l'instance avant de décider) ; c'est une décision de Paul. Si le schéma de la base change entre 2.10.8 et 2.11.1 (`database.py` : copie seulement quand la version du schéma change ; changement non vérifié ici), la migration copie `library.db` en `library.db.backup`, qui garde l'ancienne clé ; la présence de cette copie n'est pas observée. Les sauvegardes Velero la gardent aussi : seule la révocation la neutralise.
- Exposition passée (constat, pas déduction) : tant que la version 2.10.x était déployée, la clé figurait dans l'API MA (`provider_mappings[].url`) et dans les journaux du pod (URL de flux, d'où le masquage `apiKey` de ce runbook). Surface d'exposition : l'API interne derrière le Gateway (non publique), qui exigeait un jeton MA valide ; le compte Polyfin `svc-music-assistant` n'est pas administrateur. Ce que le constat **ne** dit pas : qui a effectivement lu la clé, ni sur quelle fenêtre.
- Renouvellement de la clé (qualifié séparément de l'exposition) : c'est le contrôle qui ferme l'exposition, ce n'est pas une protection déjà acquise. La valeur exposée est le **jeton d'accès** obtenu avec le compte Polyfin `svc-music-assistant` (racine `polyfin` dans homelab-infra, secret `APP_MA_POLYFIN_PASSWORD` dans Doppler `cluster/prd`), donc hors de ce dépôt ; le renouvellement n'est pas fait dans la PR du bump. Il a **deux volets** : changer le mot de passe et **révoquer** les jetons déjà émis. Dans Polyfin 0.117.2 (lecture du code, STATIC : `internal/accounts/accounts.go`, `updateUser` puis `signOutEverywhere`), un changement de mot de passe supprime les appareils du compte, donc leurs jetons, sauf la session qui fait elle-même le changement : le changement doit donc venir d'un administrateur ou du provider OpenTofu, pas du jeton exposé. La racine `polyfin` de homelab-infra génère ce mot de passe (`random_password.svc_music_assistant`, envoyé en écriture seule par `password_wo`) : le changer passe par elle, puis la valeur va dans Doppler, puis dans MA. Ni la réapplication d'une nouvelle valeur `password_wo` ni le chemin vers Doppler ne sont qualifiés ici. `ma-reconcile-apply` n'envoie le mot de passe qu'à la **création** du fournisseur ; `ma-reconcile-resync` le renvoie à l'instance existante, sans la supprimer ([procédure](music-assistant-reconcile.md#changement-du-mot-de-passe-polyfin-plt-1001)). La lecture Polyfin est coupée entre les deux gestes. La preuve (RUNTIME, sans jamais afficher la valeur) : la clé substituée est acceptée par Polyfin et l'ancienne est refusée (401), le compte restant non administrateur. Tant que ces deux volets ne sont pas prouvés, la protection reste ouverte : cette version ferme l'écriture de la clé dans les nouveaux mappings, pas l'exposition. État au moment du bump : substitution NOT_TESTED (non faite), révocation NOT_TESTED (non faite, effet lu dans le code Polyfin seulement).

## Entrée Home Assistant `music_assistant`

L'intégration ne se crée pas par OpenTofu : son flux de configuration a une étape `auth` externe. Procédure retenue (homelab-infra#791) :

1. Créer l'entrée par l'API du flux de HA avec `{"code": <jeton MA>}` (jeton `svc-home-assistant`, jamais affiché).
2. L'importer dans l'état OpenTofu (`homeassistant_integration.music_assistant`) ; la ressource porte `ignore_changes` sur `steps`.
3. HA stocke ensuite son propre jeton MA : la rotation du jeton Doppler ne change pas l'entrée existante.

Vérification : `ha.py` en lecture (entrées de configuration, `media_player.*` de MA présents) puis un `play_media` sur Salon.

## Suivi long terme

MA 2.11.1 stable est la version épinglée dans ce dépôt (preuve STATIC : Git ; ni RECONCILED ni RUNTIME tant que le merge n'est pas passé et qu'Argo n'a pas synchronisé). À cette version, MA n'écrit plus l'`api_key` dans `provider_mappings[].url`. Reste : contrôler les lignes déjà stockées, renouveler et révoquer la clé (section « Fuite de la clé Polyfin »).
