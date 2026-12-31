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
| Karakeep | **faite (30/12)** : clé `ak2_<keyId 20 hex>_<secret 32 hex>` calculée par la passerelle (sha256 de graine:karakeep:sujet) | `apiKey.keyHash` = base64(sha256(secret)), sans sel (lu dans Karakeep 0.36.0, `packages/trpc/auth.ts`) ; le compte est `account.accountId` = sujet Authentik | conteneur `cle-assistant` du pod `web` (SQLite, modèle TREK) : écrit la table `apiKey` seulement, portées `bookmarks`, `lists`, `tags`, `highlights` en lecture et écriture, `assets` en lecture ; une clé supprimée par la personne n'est pas recréée (`--rouvrir`) |
| Grist | **faite (31/12)** : clé calculée par la passerelle, sha256 de graine:grist:sujet Authentik | `users.api_key`, clé stockée en clair (lu dans Grist 1.7.23) ; Grist garde le sujet à la connexion (`GRIST_IDP_EXTRA_PROPS=sub`, `users.options.ssoExtraInfo.sub`) | conteneur `cle-assistant` du pod `grist` (SQLite) : écrit `users.api_key` seulement ; une clé propre à la personne n'est jamais remplacée, une clé supprimée par la personne n'est pas recréée (`--rouvrir`) ; chaque personne doit s'être connectée à Grist une fois depuis l'activation du réglage |
| Vikunja | **fait (draft)** : jeton calculé, tâche `vikunja-assistant` | `api_tokens.token_sha256` : sha256 simple du jeton entier (2.8.0, `HashAPIToken` ; les colonnes PBKDF2 ne servent qu'aux jetons d'avant), donc plus léger qu'annoncé | tâche SQL de même forme qu'Immich |
| PinePods | **fait (draft)** : clé calculée de l'adresse signée, tâche `pinepods-assistant` | `APIKeys.apikey` en clair, comparée telle quelle (0.9.2) ; **aucun sujet Authentik** : PinePods relie un compte par l'adresse | tâche SQL ; portée Authentik `podcasts` (revendication `courriel_podcasts`) |
| RomM | **fait (draft)** : jeton calculé du sujet signé, tâche `romm-assistant` | `client_tokens.hashed_token` : sha256 simple du jeton entier `rmm_…` (5.5.2, `hash_client_token`) ; sujet dans `users.oidc_sub` | tâche SQL de même forme que Vikunja |
| BookOrbit | **fait (31/12)** : clé calculée par la passerelle, sha256 de graine:bookorbit:sujet, convertie en jeton `bok_` par le traducteur | `api_keys.token_hash` : sha256 du jeton entier ; le jeton porte une somme CRC32 en base 62 vérifiée avant la base (`hasValidApiKeyChecksum`, 3.13.0) ; `users.oidc_subject` garde le sujet Authentik | tâche `bookorbit-assistant` (CronJob SQL, rôle `bookorbit_assistant` sans droit sur les tables, fonction `mes_applications.synchroniser`) : une clé `write` sans droit propre par compte lié ; elle pose aussi le droit `api_keys` sur ces comptes, sans lequel BookOrbit refuse toute clé (chaque personne peut alors créer ses propres clés ; noter avant le premier passage les comptes qui l'avaient déjà) ; une clé supprimée par la personne n'est pas recréée. Traducteur `bookorbit-traducteur` (Python, sans graine ni base) : convertit la valeur de la passerelle en jeton, relaie vers BookOrbit |
| Polyfin (module musique, kube-ops#3428) | **fait (draft)** : mot de passe d'application calculé (16 premiers caractères hexadécimaux de sha256(graine:polyfin:sujet)), tâche `polyfin-assistant` | `app_links.secret_hash` = sha256 du mot de passe (code lu, 0.174.0, `AppLinkByToken`) ; la copie scellée n'est utile qu'à la connexion par jeton salé | tâche SQL de même forme qu'Immich, un lien `subsonic` par compte ; refusée si le réglage `subsonic_apps` du serveur ou de la personne est fermé |

## Plan

1. **Fait** : écritures Mealie par la clé calculée existante (retire un geste, ajoute une route d'écriture ; il touche les droits des assistants).
2. **Premier lot de tâches** : Grist, Karakeep, Sure (lecture du code d'abord ; rôle de base borné, graine, empreinte seule). Touche secrets, rôles de base et identités : **aucune activation ni fusion sans l'accord de po**.
3. Applications dont la clé n'est pas inscriptible sans fork : consignées ici, geste conservé (une clé, une fois).

## Preuve attendue (lot 2)

Deux comptes de test ; clé calculée jamais écrite en clair hors graine ; la personne A ne lit pas la donnée de B ; retrait de la connexion coupe l'accès.

## Sure et Vikunja : fait (PR en brouillon, `STATIC` + SQL jeté)

- **Vikunja** : jeton `tk_` + sha256(graine:vikunja:sujet) ; la tâche écrit `token_sha256` (sha256 du jeton entier) pour chaque compte actif lié à `https://auth.smadja.dev/application/o/vikunja/`, au sujet unique, hors robots. Droits fixés dans `droits()` : lecture et création de projets, tâches, étiquettes, commentaires, et mise à jour des tâches (champs bornés par la passerelle, PLT-1196) ; aucune suppression. Écart avec l'audit : pas de sel, donc pas de calcul hors SQL.
- **Sure** : clé = sha256(graine:sure:sujet), 64 caractères hexadécimaux ; la tâche écrit `api_keys.display_key` **en clair** (portée `read_write`, source `web`, visible et révocable dans les réglages de la personne), pour chaque compte actif à un seul lien OIDC. Elle refuse d'écrire si une valeur chiffrée apparaît. Accord de po requis sur la clé en clair avant l'activation (`budget-assistant.md`).
- Pour les deux : graine faite dans le cluster, lue par la passerelle par un store dédié (`k8s-vikunja`, `k8s-sure`), rôle PostgreSQL sans droit de table, une fonction `SECURITY DEFINER`, politique réseau de sortie limitée à DNS et à la base. Plus aucune clé collée : la garde `X-Cle-Personnelle` est retirée des routes `budget` et `taches`.
- Preuve : `tests/harness/vikunja-assistant-test.sh` et `sure-assistant-test.sh` (PostgreSQL 16 jetable : inscription, rotation, jeton supprimé jamais recréé, comptes exclus, rôle sans droit, schéma changé, `public` ouvert). `RUNTIME` : `NOT_TESTED` (rien n'est déployé ; essai à deux comptes à faire).

## PinePods et RomM : fait (PR en brouillon, `STATIC` + SQL jeté)

- **RomM** : jeton `rmm_` + sha256(graine:romm:sujet) ; la tâche écrit `client_tokens.hashed_token` (sha256 du jeton entier) pour chaque compte actif dont `oidc_issuer` est le client `romm` et dont `oidc_sub` est unique. Portées fixes dans `droits()` : `me.read roms.read platforms.read firmware.read collections.read assets.read roms.user.read roms.user.write collections.write assets.write` ; ni `roms.write`, ni `users.*`, ni `tasks.run`. Sans échéance. RomM croise ces portées avec celles du rôle de la personne : un rôle « lecture » (`family`) garde la lecture seule, les quatre écritures de la route lui répondent 403 (comme avant).
- **PinePods** : PinePods ne stocke aucun sujet Authentik (`oidc_subject` n'est jamais écrit) ; il relie une connexion à un compte **par l'adresse**. La clé suit donc l'adresse : nouvelle portée Authentik `podcasts` (revendication `courriel_podcasts`, mêmes gardes que `documents` et `recettes` : adresse unique, non modifiable par la personne), clé = sha256(graine:pinepods:adresse), en clair dans `APIKeys` comme toute clé PinePods. Deux formes quand l'adresse a des majuscules (comme Mealie). Jamais pour `background_tasks`, une adresse vide, avec espaces ou portée par deux comptes. La clé propre de la personne n'est jamais touchée. Une clé supprimée par la personne n'est jamais recréée, même après un changement de graine. Reste : la personne peut changer l'adresse de son compte PinePods ; si elle prend celle d'une personne sans compte PinePods, l'assistant de cette dernière agirait sur le compte de la première (aucune lecture de données de l'autre ; PinePods a déjà ce défaut pour la connexion Authentik). `NOT_PROVEN` en service.
- Les personnes déjà connectées à `/podcasts/mcp` doivent se reconnecter une fois (consentement à la portée `podcasts`).
- Pour les deux : même plomberie que Vikunja (graine faite dans le cluster, stores `k8s-romm` et `k8s-pinepods`, rôle sans droit de table, fonction `SECURITY DEFINER`, sortie réseau limitée à DNS et à la base). La garde `X-Cle-Personnelle` est retirée des routes `jeux` et `podcasts`. Preuve : `tests/harness/romm-assistant-test.sh` et `pinepods-assistant-test.sh` (PostgreSQL 16 jetable). `RUNTIME` : `NOT_TESTED` (rien n'est déployé ; essai à deux comptes à faire). RomM dort à zéro réplique : la tâche des droits attend ses tables (10 min au plus).

## Compte d'avance : zéro geste après la connexion Authentik (30/12/2026, conception)

**Conclusion.** Une personne qui arrive dans Authentik garde aujourd'hui un geste par application : **la première connexion**. Les tâches d'inscription ci-dessus ne lisent que les comptes qui existent déjà dans l'application (Immich : `eligibles` part de `public."user"`). Tant que la personne n'a pas ouvert l'application une fois, elle n'a ni compte ni clé, et son assistant répond « aucun compte ». Les connecteurs génériques ne suffisent donc pas seuls ; il manque la création du compte. Statut : `STATIC`, conception ; rien n'est déployé (`NOT_TESTED`). Pas d'essai d'isolation : les modules sont déjà essayés un à un ; seule une application neuve en demande un.

### Voie retenue : une liste de personnes, un adaptateur par application

1. **Compte de service `accueil-lecture`** (`identity-accueil-lecture.yaml`) : rôle `authentik_core.view_user` seul (aucun droit d'écriture, de groupe, de jeton, de flux ni d'usurpation). **Un jeton par application**, généré dans le cluster (`extra/oidc-immich--accueil.yaml` pour Immich ; chaque application ajoute le sien : source, nom dans `eso-k8s-auth-reader`, `envFrom`, entrée de blueprint ; la garde `eso-k8s-store-guard` n'admet que `oidc-<ns>--…`), classe T3, jamais dans Doppler ni dans Git), lisible par le store `k8s-auth` (nom ajouté à `eso-k8s-auth-reader`).
2. **Liste des personnes** : l'init container de la tâche de l'application lit `core/users/?groups_by_name=family&is_active=true&type=internal` (champs `uid` = sujet signé, `email`, `name`) et la dépose dans un `emptyDir` en mémoire. Authentik en panne ou jeton absent : liste vide, les clés des comptes existants restent inscrites. Aucun nom ni e-mail dans Git.
3. **Adaptateur par application** : la tâche d'inscription crée d'abord la ligne de compte absente (sujet, e-mail, nom), puis inscrit la clé comme avant. L'application relie la première connexion réelle à cette ligne. Gardes : schéma vérifié colonne par colonne, liste illisible = rien d'écrit, sujet inscrit dans une table de suivi (compte supprimé : jamais recréé), adresse déjà prise, administrateurs, robots et comptes inactifs ignorés.
4. **Retrait** : une personne retirée du groupe sort de la liste ; la tâche retire la clé, jamais le compte ni ses données.

**Fait dans cette PR : Immich** (pilote). `accueillir(liste text)`, `SECURITY DEFINER`, seule autre fonction exécutable du rôle borné ; sortie réseau de la tâche élargie à Authentik (port 9000), entrée ouverte à la tâche sur Authentik. Preuve : `tests/harness/immich-assistant-test.sh` (PostgreSQL 16 jetable) `PASS` : création, clé inscrite dans la même passe, rejeu sans doublon, compte supprimé jamais recréé, adresse prise, administrateur, robot, inactif, liste vide ou piégée. Niveau `STATIC` ; schéma réel d'Immich 3.4.3 (colonnes sans défaut de `user`) `NOT_PROVEN` : le premier passage réel le dira, la tâche échoue sans rien écrire si une colonne manque.

### Voies écartées

- **Première connexion simulée** (la tâche joue le parcours OIDC au nom de la personne) : exige l'usurpation d'identité d'Authentik, donc un droit capable de devenir Paul. Refusé.
- **SCIM sortant d'Authentik** : aucune des applications étudiées n'accepte SCIM en entrée.
- **Un CronJob unique pour toutes les bases** : réunirait tous les accès (voir `assistants-cle-calculee.md`).

### Par application

| Application | Compte créé à la première connexion | Création d'avance | Reste à lire |
|---|---|---|---|
| Immich | oui (`autoRegister`) | **fait** : ligne `user` (`email`, `name`, `oauthId`) ; Immich relie par `oauthId` | premier passage réel |
| Mealie | oui (`OIDC_SIGNUP_ENABLED`) | utilisateur + foyer ; la clé suit l'e-mail | création du foyer |
| Vikunja, RomM, PinePods | à lire | ligne de compte + lien (sujet ou e-mail) | schéma |
| Paperless, Miniflux, Sure, Karakeep, Grist, BookOrbit, Polyfin, TREK | à lire | à lire ; Sure et Karakeep créent un foyer ou un espace | schéma, règle de rattachement |

Ordre : pilote Immich (fait), puis une application par PR dans l'ordre du tableau, chacune avec son test PostgreSQL jetable. Une application dont le compte ne peut pas être créé sans fork garde la première connexion, consignée ici.

### Accord

Accord nommé de po donné le 30/12/2026 pour kube-ops#3458 : lecture des utilisateurs Authentik, écriture de comptes dans les bases des applications. Le jeton est généré dans le cluster : aucune clé Doppler à créer.

## Grist : retour arrière (kube-ops#3474)

Un `git revert` ne retire pas les clés déjà inscrites, et le Secret de graine survit au revert (`CreatedOnce` + `Orphan`). Ordre à suivre : (1) supprimer le Secret `grist-assistant-seed` du namespace `grist` ; (2) attendre que le conteneur `cle-assistant` retire les clés de la tâche (journal « clés retirées ») ; (3) seulement ensuite, revert de la PR. Grist stocke `users.api_key` en clair : à savoir pour les sauvegardes. Faire une sauvegarde fraîche de `grist-data` avant le premier passage de la tâche.

## BookOrbit : retour arrière (traducteur et tâche)

Un `git revert` ne retire pas les clés déjà inscrites, et le Secret de graine survit au revert (`CreatedOnce` + `Orphan`). Ordre à suivre : (1) supprimer le Secret `bookorbit-assistant-seed` du namespace `media` ; (2) la tâche refuse alors sans graine : supprimer à la main, sous le propriétaire de la base, les lignes de `api_keys` nommées « Assistant (Mes applications) » ; (3) seulement ensuite, revert de la PR. Le droit `api_keys` posé sur les comptes reste : le retour arrière ne l'enlève pas. Il n'est pas anodin, car chaque personne peut ensuite créer ses propres clés dans BookOrbit (page « Clés d'API »). Avant le premier passage de la tâche, noter la liste des comptes qui avaient déjà ce droit (`SELECT u.username FROM users u JOIN user_permissions p ON p.user_id = u.id WHERE p.permission_name = 'api_keys'`, sous le propriétaire de la base) pour pouvoir retirer le droit aux autres. BookOrbit n'est pas sauvegardé (PLT-1099, décision du 26/12/2026) : la table `mes_applications.cle_assistant` se refait seule.
