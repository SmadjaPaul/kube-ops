# Chasse aux fantômes

Service familial de retrait des données chez les courtiers. Code et guide : [f-ck_data_brokers](https://github.com/SmadjaPaul/f-ck_data_brokers). Manifestes : `k8s/applications/catalog/fantomes`.

- Accès : groupes `family` et `authentik-admins`. Depuis Internet, derrière Cloudflare Access puis Authentik en une seule connexion (D-2026-12-30-01) ; la route est posée par une PR à part, après l'application Access.
- Chaque lettre part de `demandes@smadja.dev`, avec le mandat de la personne, après sa confirmation dans l'interface. Un agent prépare, il ne confirme jamais.
- Les réponses de toute la famille arrivent dans cette boîte : qui en a le mot de passe peut les lire. Il est créé par homelab-infra (`terraform/migadu-lechaplais`), sous `APP_FANTOMES_MAIL_*`.
- Le connecteur MCP (`/mcp`) ne répond que depuis le réseau local ou NetBird : Cloudflare Access arrête un agent extérieur.
- `fantomes-cle` naît dans le cluster. Avant de passer un jour à des boîtes personnelles, mettre une clé sauvegardée à sa place.

## Retirer une personne

La retirer du groupe Authentik, **et** suspendre son compte dans la page « Administration » : ses agents et ses lettres déjà confirmées ne passent pas par Authentik.

## Alertes

| Signal | Première vérification | Action |
|---|---|---|
| `FantomesLettreAVerifier` | une lettre est restée « à vérifier » plus de 24 h | la personne regarde ses messages envoyés et répond dans l'interface |
| `FantomesMuet` | une tâche ne passe plus, ou la mesure manque : `mise run status-app fantomes` | pod arrêté : lire son journal ; pod sain : vérifier la collecte |

## Restaurer

> **Démarrer le service sur une base restaurée peut envoyer de vraies lettres.** Même dans un namespace d'essai : ne pas lancer `velero-restore-drill.sh` sur fantomes sans avoir d'abord mis `PLANIFICATEUR=0` au pod restauré.

Velero rend tout le volume, y compris `/data/repere` et la copie cohérente `/data/sauvegarde/service.db`.

1. Mettre le Deployment à zéro, restaurer, puis remplacer `/data/service.db` par la copie cohérente et supprimer `service.db-wal` et `service.db-shm`.
2. Avant de démarrer, écrire `1000000000` dans `/data/repere` : tous les envois se mettent en pause et chacun vérifie ce qui est vraiment parti. Sans cela, une lettre envoyée après la sauvegarde pourrait repartir.
3. Restauration réelle : `NOT_TESTED`.

## Revenir en arrière

Un revert retire le service et garde le volume (`Prune=false`). La base ne se rétrograde pas : pour une version plus ancienne, restaurer.
