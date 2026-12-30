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
| PinePods, BookOrbit, RomM | clé collée | `NOT_PROVEN` : code de stockage non lu | lecture du code d'abord |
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
