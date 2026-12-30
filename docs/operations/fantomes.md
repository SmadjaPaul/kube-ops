# Chasse aux fantômes

Service familial de retrait des données chez les courtiers. Code et guide : [f-ck_data_brokers](https://github.com/SmadjaPaul/f-ck_data_brokers). Manifestes : `k8s/applications/catalog/fantomes`.

- Accès : LAN et NetBird, groupes `family` et `authentik-admins`. Aucune route Internet.
- Chaque lettre part de la boîte de la personne, après sa confirmation dans l'interface. Un agent prépare, il ne confirme jamais.
- `APP_FANTOMES_DONNEES_KEY` (Doppler, créée par homelab-infra) chiffre les mots de passe de messagerie : ne jamais la régénérer.

## Retirer une personne

La retirer du groupe Authentik, **et** suspendre son compte dans la page « Administration » : ses agents et ses lettres déjà confirmées ne passent pas par Authentik.

## Alertes

| Signal | Première vérification | Action |
|---|---|---|
| `FantomesLettreAVerifier` | une lettre est restée « à vérifier » plus de 24 h | la personne regarde ses messages envoyés et répond dans l'interface |
| `FantomesMuet` | `mise run status-app fantomes` | pod arrêté : lire son journal ; pod sain : vérifier la collecte |

## Restaurer

Velero rend tout le volume, y compris `/data/repere` et la copie cohérente `/data/sauvegarde/service.db`.

1. Mettre le Deployment à zéro, restaurer, puis remplacer `/data/service.db` par la copie cohérente et supprimer `service.db-wal` et `service.db-shm`.
2. Avant de démarrer, écrire `1000000000` dans `/data/repere` : tous les envois se mettent en pause et chacun vérifie ce qui est vraiment parti. Sans cela, une lettre envoyée après la sauvegarde pourrait repartir.
3. Restauration réelle : `NOT_TESTED`.

## Revenir en arrière

Un revert retire le service et garde le volume (`Prune=false`). La base ne se rétrograde pas : pour une version plus ancienne, restaurer.
