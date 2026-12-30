# Clé calculée générique : évaluation

**Conclusion.** Oui à un code commun, non à une tâche unique : une instance par application. Faire Sure, puis Karakeep ; Vikunja à son réveil. Garder la clé collée pour PinePods et Grist. Preuve : `STATIC`, rien n'est essayé.

## Mécanisme existant

1. External Secrets tire une graine par application, dans son namespace.
2. La passerelle la lit et calcule `sha256(graine:app:sujet)` depuis le jeton signé.
3. Immich, Miniflux, SparkyFitness : un CronJob inscrit l'empreinte en SQL.
4. TREK : un conteneur du pod écrit dans SQLite. Paperless et Mealie vérifient la clé sans CronJob.
5. Schéma inattendu ou graine absente : aucune nouvelle clé.

## Conception proposée

- **Un seul CronJob : non.** Il réunirait toutes les graines et tous les accès aux bases, et n'atteint pas les SQLite de Karakeep et Grist (volume du pod).
- **Commun** : composant Kustomize (graine, tâche, réseau, alerte) et test type.
- **Adaptateur** : format de clé, requête des comptes, inscription, colonnes attendues.
- **Écriture** : PostgreSQL, rôle limité à une fonction `SECURITY DEFINER` (modèle Immich) ; SQLite, conteneur du pod (modèle TREK).
- **Personne** : sujet Authentik, commun aux applications. À défaut, e-mail signé, unique et non modifiable.
- **Garde** : clé supprimée jamais recréée ; administrateurs exclus, sauf accord de Paul.

## Par application

Aucune API d'administration trouvée pour créer la clé d'autrui.

| Application | Inscription | Compte trouvé par | Faisable | Effort | Risque |
|---|---|---|---|---|---|
| Sure | PostgreSQL `api_keys.display_key`, **en clair** sans chiffrement Rails explicite (image `NOT_PROVEN`) | `oidc_identities.uid` | oui | moyen | élevé : finances ; `read_write` permet la suppression |
| Karakeep | SQLite `apiKey` : `keyId`, SHA-256 base64, portées | `account.accountId` | oui | moyen | moyen : écriture dans la base active |
| Vikunja | PostgreSQL `api_tokens.token_sha256`, droits, échéance | `users.subject` | oui | faible | faible ; **en veille** |
| PinePods | PostgreSQL `APIKeys.apikey`, **en clair** | e-mail | oui, déconseillé | moyen | élevé : la connexion OIDC réutilise la clé la plus récente ; la révoquer peut couper la session |
| Grist | SQLite `users.api_key`, **en clair**, une par compte | `logins.email` | `NOT_PROVEN` | élevé | élevé : écrase la clé existante ; droits complets |

## Comparaison

| | Clé collée | Clé calculée |
|---|---|---|
| Geste | un par application | aucun, après une première connexion |
| Coût | nul côté cluster | adaptateur, test, relecture à chaque changement de schéma |
| Fuite | une personne ; l'assistant garde la clé | graine : tous les comptes de l'application ; l'assistant ne voit rien |
| Surface | aucune écriture en base | rôle SQL ou conteneur, accès réseau à la base |
| Avant consentement | aucune clé | clé dormante |
| Rotation | chaque personne recolle | renommer l'ExternalSecret source |
| Révocation | supprimer la clé | idem, ou consentement Authentik (5 min) |

Relecture de Paul (CODEOWNERS) : `config.yaml`, Authentik, stores, RBAC, politique Kyverno. Réseau : la base de Sure n'admet que Sure ; ouvrir la tâche.

La clé collée s'écarte de D-2026-12-28-03 (« Personne ne crée ni ne colle de clé »), mais reste tenable à deux ou trois.

## Recommandation

1. **Maintenant** : clés collées, essai à deux comptes.
2. **Sure**, pilote. Préalables : sauvegarde récente, accord de Paul sur la clé en clair.
3. **Karakeep** : prouve la voie SQLite ; portées `bookmarks`, `lists`, `tags`.
4. **Vikunja** : au réveil.
5. **PinePods, Grist** : ne pas faire.
6. Ne pas migrer l'existant. Si le pilote échoue, garder la clé collée.
