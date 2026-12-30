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
| Mealie (écriture) | clé collée | jeton API de la personne, mêmes droits que la lecture | **aucune tâche** : la clé calculée de lecture porte déjà les droits de la personne ; seule la liste d'opérations de la passerelle limite. Route d'écriture à part, même clé. |
| Immich (écriture : métadonnées) | clé collée | clé par personne à portées | une troisième clé dormante calculée avec la portée voulue (même tâche que les deux existantes) |
| Sure | clé collée | table `api_keys`, stockée en clair (`NOT_PROVEN`, déploiement sans clés Rails) | tâche d'inscription (déjà décrite dans `assistants-modele-acces.md`). Autre voie : Sure émet des jetons OAuth par utilisateur sur `/mcp` (Doorkeeper), mais Sure est alors son propre serveur d'autorisation, pas Authentik. |
| Karakeep | clé collée | clé `ak2_<id>_<secret>`, secret haché en base (`NOT_PROVEN` : algorithme à lire) | tâche d'inscription (id + empreinte) si le hachage est sans sel secret |
| Grist | clé collée | clé du compte en base, lecture en clair (`NOT_PROVEN`) | tâche d'inscription ; plus simple |
| Vikunja | clé collée (`tk_`) | jeton haché avec sel en base (`NOT_PROVEN`) | tâche d'inscription possible mais plus lourde (calcul de l'empreinte avec sel) |
| PinePods, BookOrbit, RomM | clé collée | `NOT_PROVEN` : code de stockage non lu | lecture du code d'abord |
| Polyfin (module musique, kube-ops#3428) | clé collée : le mot de passe d'application de la personne (pas une clé admin globale) | jeton propre à la personne, créé dans Polyfin | clé calculée si Polyfin accepte l'inscription d'un jeton par un rôle borné ; `NOT_PROVEN` (stockage non lu) |

## Plan

1. **Ce lot, sans droit nouveau** : écritures Mealie par la clé calculée existante (retire un geste, ajoute une route d'écriture ; il touche les droits des assistants : accord de po, numéro de PR).
2. **Premier lot de tâches** : Grist, Karakeep, Sure (lecture du code d'abord ; rôle de base borné, graine, empreinte seule). Touche secrets, rôles de base et identités : **aucune activation ni fusion sans l'accord de po**.
3. Applications dont la clé n'est pas inscriptible sans fork : consignées ici, geste conservé (une clé, une fois).

## Preuve attendue (lot 2)

Deux comptes de test ; clé calculée jamais écrite en clair hors graine ; la personne A ne lit pas la donnée de B ; retrait de la connexion coupe l'accès.
