# Enrôlement des assistants : sans clé à coller (audit par application)

**Conclusion.** po a décidé le 28/12/2026 que personne ne crée ni ne colle de clé (D-2026-12-28-03, homelab-infra). Huit modules du 30/12 (Karakeep, Grist, Vikunja, PinePods, BookOrbit, RomM, écritures Mealie et Immich) et Sure demandent pourtant une clé collée : ils s'écartent de cette décision. Cette page dit pourquoi, application par application, et comment retirer le geste. Statut : `STATIC` ; aucune ligne de base lue en service (`NOT_TESTED`).

## Ce que « OAuth » veut dire ici

- **Côté personne** : elle ajoute la connexion, la passerelle MCP l'enrôle par OAuth Authentik (page de consentement, « Connecter OAuth »). Aucune valeur à copier.
- **Côté application** : aucune application étudiée n'accepte un jeton Authentik sur son API. La passerelle présente donc à l'application une clé **calculée** (HMAC de l'identité signée et d'une graine du cluster), inscrite d'avance dans l'application par une tâche. Modèle en service : Immich (`k8s/applications/media/immich/assistant.yaml`, rôle PostgreSQL borné, empreinte seule en base), Paperless, Miniflux, Mealie, SparkyFitness, TREK.
- **Sans fork.** Le geste « clé collée » n'existe que là où cette tâche n'est pas encore écrite.

## Audit

| Application | Aujourd'hui | Où l'application garde la clé | Retirer le geste |
|---|---|---|---|
| Paperless, Miniflux, Mealie (lecture), Immich (lecture, albums), SparkyFitness, TREK (po), OpenCloud, Home Assistant | sans geste | n/a | rien |
| Mealie (écriture) | sans geste (30/12, kube-ops#3441) | n/a | **aucune tâche** : la clé calculée de lecture est traduite par le pod de Mealie en jeton du compte ; le traducteur admet sept écritures (liste fermée de chemins, pas de DELETE). Route `cuisine`, portée `cuisine`. |
| Immich (écriture : métadonnées) | **fait (draft)** : route `galerie`, clé calculée `immich-edition` (7 permissions, sans suppression) | table `api_key`, empreinte seule | troisième usage `edition` de la tâche Immich existante ; portée Authentik `photos_edition` |
| Sure | **fait (draft)** : clé calculée, tâche `sure-assistant` | table `api_keys`, stockée en clair (`NOT_PROVEN`, déploiement sans clés Rails) | tâche d'inscription (déjà décrite dans `assistants-modele-acces.md`). Autre voie : Sure émet des jetons OAuth par utilisateur sur `/mcp` (Doorkeeper), mais Sure est alors son propre serveur d'autorisation, pas Authentik. |
| Karakeep | clé collée | clé `ak2_<id>_<secret>`, secret haché en base (`NOT_PROVEN` : algorithme à lire) | tâche d'inscription (id + empreinte) si le hachage est sans sel secret |
| Grist | clé collée | clé du compte en base, lecture en clair (`NOT_PROVEN`) | tâche d'inscription ; plus simple |
| Vikunja | **fait (draft)** : jeton calculé, tâche `vikunja-assistant` | `api_tokens.token_sha256` : sha256 simple du jeton entier (2.8.0, `HashAPIToken` ; les colonnes PBKDF2 ne servent qu'aux jetons d'avant), donc plus léger qu'annoncé | tâche SQL de même forme qu'Immich |
| PinePods | **fait (draft)** : clé calculée de l'adresse signée, tâche `pinepods-assistant` | `APIKeys.apikey` en clair, comparée telle quelle (0.9.2) ; **aucun sujet Authentik** : PinePods relie un compte par l'adresse | tâche SQL ; portée Authentik `podcasts` (revendication `courriel_podcasts`) |
| RomM | **fait (draft)** : jeton calculé du sujet signé, tâche `romm-assistant` | `client_tokens.hashed_token` : sha256 simple du jeton entier `rmm_…` (5.5.2, `hash_client_token`) ; sujet dans `users.oidc_sub` | tâche SQL de même forme que Vikunja |
| BookOrbit | clé collée, **geste conservé** | `api_keys.token_hash` : sha256 simple, mais le jeton porte une **somme de contrôle CRC32 en base 62** vérifiée avant la base (`hasValidApiKeyChecksum`, 3.13.0) | impossible à calculer côté passerelle (le CEL n'a ni CRC32 ni base 62). Voies : un traducteur dans le pod de BookOrbit (modèle Mealie), ou un correctif amont. `NOT_PROVEN` : aucune des deux n'est écrite |
| Polyfin (module musique, kube-ops#3428) | **fait (draft)** : mot de passe d'application calculé (16 premiers caractères hexadécimaux de sha256(graine:polyfin:sujet)), tâche `polyfin-assistant` | `app_links.secret_hash` = sha256 du mot de passe (code lu, 0.174.0, `AppLinkByToken`) ; la copie scellée n'est utile qu'à la connexion par jeton salé | tâche SQL de même forme qu'Immich, un lien `subsonic` par compte ; refusée si le réglage `subsonic_apps` du serveur ou de la personne est fermé |

## Plan

1. **Fait** : écritures Mealie par la clé calculée existante (retire un geste, ajoute une route d'écriture ; il touche les droits des assistants).
2. **Premier lot de tâches** : Grist, Karakeep, Sure (lecture du code d'abord ; rôle de base borné, graine, empreinte seule). Touche secrets, rôles de base et identités : **aucune activation ni fusion sans l'accord de po**.
3. Applications dont la clé n'est pas inscriptible sans fork : consignées ici, geste conservé (une clé, une fois).

## Preuve attendue (lot 2)

Deux comptes de test ; clé calculée jamais écrite en clair hors graine ; la personne A ne lit pas la donnée de B ; retrait de la connexion coupe l'accès.

## Sure et Vikunja : fait (PR en brouillon, `STATIC` + SQL jeté)

- **Vikunja** : jeton `tk_` + sha256(graine:vikunja:sujet) ; la tâche écrit `token_sha256` (sha256 du jeton entier) pour chaque compte actif lié à `https://auth.smadja.dev/application/o/vikunja/`, au sujet unique, hors robots. Droits fixés dans `droits()` : lecture et création de projets, tâches, étiquettes, commentaires ; ni mise à jour ni suppression. Écart avec l'audit : pas de sel, donc pas de calcul hors SQL.
- **Sure** : clé = sha256(graine:sure:sujet), 64 caractères hexadécimaux ; la tâche écrit `api_keys.display_key` **en clair** (portée `read_write`, source `web`, visible et révocable dans les réglages de la personne), pour chaque compte actif à un seul lien OIDC. Elle refuse d'écrire si une valeur chiffrée apparaît. Accord de po requis sur la clé en clair avant l'activation (`budget-assistant.md`).
- Pour les deux : graine faite dans le cluster, lue par la passerelle par un store dédié (`k8s-vikunja`, `k8s-sure`), rôle PostgreSQL sans droit de table, une fonction `SECURITY DEFINER`, politique réseau de sortie limitée à DNS et à la base. Plus aucune clé collée : la garde `X-Cle-Personnelle` est retirée des routes `budget` et `taches`.
- Preuve : `tests/harness/vikunja-assistant-test.sh` et `sure-assistant-test.sh` (PostgreSQL 16 jetable : inscription, rotation, jeton supprimé jamais recréé, comptes exclus, rôle sans droit, schéma changé, `public` ouvert). `RUNTIME` : `NOT_TESTED` (rien n'est déployé ; essai à deux comptes à faire).

## PinePods et RomM : fait (PR en brouillon, `STATIC` + SQL jeté)

- **RomM** : jeton `rmm_` + sha256(graine:romm:sujet) ; la tâche écrit `client_tokens.hashed_token` (sha256 du jeton entier) pour chaque compte actif dont `oidc_issuer` est le client `romm` et dont `oidc_sub` est unique. Portées fixes dans `droits()` : `me.read roms.read platforms.read firmware.read collections.read assets.read roms.user.read roms.user.write collections.write assets.write` ; ni `roms.write`, ni `users.*`, ni `tasks.run`. Sans échéance. RomM croise ces portées avec celles du rôle de la personne : un rôle « lecture » (`family`) garde la lecture seule, les quatre écritures de la route lui répondent 403 (comme avant).
- **PinePods** : PinePods ne stocke aucun sujet Authentik (`oidc_subject` n'est jamais écrit) ; il relie une connexion à un compte **par l'adresse**. La clé suit donc l'adresse : nouvelle portée Authentik `podcasts` (revendication `courriel_podcasts`, mêmes gardes que `documents` et `recettes` : adresse unique, non modifiable par la personne), clé = sha256(graine:pinepods:adresse), en clair dans `APIKeys` comme toute clé PinePods. Deux formes quand l'adresse a des majuscules (comme Mealie). Jamais pour `background_tasks`, une adresse vide, avec espaces ou portée par deux comptes. La clé propre de la personne n'est jamais touchée. Une clé supprimée par la personne n'est jamais recréée, même après un changement de graine. Reste : la personne peut changer l'adresse de son compte PinePods ; si elle prend celle d'une personne sans compte PinePods, l'assistant de cette dernière agirait sur le compte de la première (aucune lecture de données de l'autre ; PinePods a déjà ce défaut pour la connexion Authentik). `NOT_PROVEN` en service.
- Les personnes déjà connectées à `/podcasts/mcp` doivent se reconnecter une fois (consentement à la portée `podcasts`).
- Pour les deux : même plomberie que Vikunja (graine faite dans le cluster, stores `k8s-romm` et `k8s-pinepods`, rôle sans droit de table, fonction `SECURITY DEFINER`, sortie réseau limitée à DNS et à la base). La garde `X-Cle-Personnelle` est retirée des routes `jeux` et `podcasts`. Preuve : `tests/harness/romm-assistant-test.sh` et `pinepods-assistant-test.sh` (PostgreSQL 16 jetable). `RUNTIME` : `NOT_TESTED` (rien n'est déployé ; essai à deux comptes à faire). RomM dort à zéro réplique : la tâche des droits attend ses tables (10 min au plus).
