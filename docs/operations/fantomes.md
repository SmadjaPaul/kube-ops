# Chasse aux fantômes

Service familial de retrait des données chez les courtiers. Code et guide : [f-ck_data_brokers](https://github.com/SmadjaPaul/f-ck_data_brokers). Manifestes : `k8s/applications/catalog/fantomes`.

- Accès : groupes `family` et `authentik-admins`. Depuis Internet, derrière Cloudflare Access puis Authentik en une seule connexion (D-2026-12-30-01).
- Chaque lettre part de `demandes@smadja.dev`, avec le mandat de la personne, après sa confirmation dans l'interface. Un agent prépare, il ne confirme jamais.
- Les réponses de toute la famille arrivent dans cette boîte : qui en a le mot de passe peut les lire. Il est créé par homelab-infra (`terraform/migadu-lechaplais`), sous `APP_FANTOMES_MAIL_*`.
- Le connecteur MCP (`/mcp`) ne répond que depuis le réseau local ou NetBird : Cloudflare Access arrête un agent extérieur.
- `fantomes-cle` naît dans le cluster. Avant de passer un jour à des boîtes personnelles, mettre une clé sauvegardée à sa place.

## Agents personnels (« Ma chasse aux fantômes »)

Chaque personne du groupe `family` peut ajouter la connexion « Ma chasse aux fantômes » (`/fantomes/mcp` de la passerelle MCP) : son agent lit sa chasse et prépare le travail, sur ses seules données. Aucune clé à créer ni à coller (D-2026-12-28-03).

- **Clé calculée.** La passerelle présente `fg_` + sha256(graine:fantomes:sujet signé). L'application (`PASSERELLE_GRAINE`, même graine) ouvre le seul compte actif dont c'est le calcul, au niveau « préparer », avec la présence de 30 jours des jetons. Le sujet est le `hashed_user_id` Authentik, le même pour le client `fantomes` de l'application et pour `mcp-fantomes` (même hypothèse que TREK) : **à prouver avec une vraie connexion** (`NOT_PROVEN`).
- **Graine.** Faite dans le cluster (`assistant-seed.yaml`, générateur `CreatedOnce`), lue par la passerelle par le store `k8s-fantomes` (un seul Secret, un seul namespace de destination). Rotation : renommer l'ExternalSecret source. Rotation = toutes les clés changent, rien d'autre.
- **Outils.** Liste fermée dans la route : lire (`etat`, `societes`, `fiche_societe`, `demandes`, `demande`, `lettre`, `notes`, `journal`, `traces`, `protection`, `comptes_en_ligne`, `adresses`, `risques`) et préparer (`completer_profil`, `preparer_demandes`, `ecarter_lettre`, `preparer_relances`, `preparer_suite`, `ajouter_note`, `noter_trace`, `conseiller_trace`, `importer_comptes`, `compte_pret`, `chercher_adresse`). Aucun outil ne confirme, n'envoie ni n'ajoute d'adresse à chercher : la personne déclare ses adresses sur la page web.
- **Retirer l'accès.** Retirer la personne du groupe, suspendre son compte dans « Administration » (la clé n'ouvre plus rien), ou supprimer la connexion côté Authentik.
- **Preuve.** `STATIC` : contrat de la passerelle, gardes ESO, tests de l'application (isolation entre deux comptes). `RUNTIME` : `NOT_TESTED`. À faire avant d'annoncer : une connexion réelle de deux personnes, chacune ne voyant que ses données.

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

## Moteur de recherche (OpenOSINT)

`moteur.yaml` déploie `fantomes-moteur`, l'image `f-ck_data_brokers-moteur` (dossier `moteur/` du dépôt de l'appli), par empreinte. C'est le seul composant qui envoie une valeur donnée par une personne (courriel ou pseudo, page « Mes adresses ») à des sites tiers.

- Isolation imposée par le réseau, pas par la confiance : entrée de l'appli `fantomes` seule sur 8080 ; sortie DNS et TCP 80/443 vers l'Internet public, hors 10/8, 172.16/12, 192.168/16, 100.64/10, 169.254/16 (cluster, LAN, métadonnées cloud). Pas de jeton d'API Kubernetes, pas de volume, pas de base.
- Clé `fantomes-sonde` (`SONDE_CLE`, classe T3) faite dans le cluster, lue par l'appli et le moteur ; la perdre ne coûte rien (régénérée). L'appli compte et journalise chaque recherche avant l'appel (10 par jour et par personne).
- Mise à jour : nouveau tag `moteur-vX.Y.Z` dans le dépôt de l'appli, puis l'empreinte ici. Licence : holehe est sous GPL-3.0, le code est public.
- `NOT_TESTED` : recherche réelle du moteur, effet du filtre sortant sur un site réel.
