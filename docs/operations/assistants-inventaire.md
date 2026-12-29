# Inventaire : l'assistant de chaque personne dans les applications auto-hébergées

**Conclusion.** Sur 20 applications personnelles, 6 sont déjà reliées en lecture (certaines avec une écriture bornée), 1 est en brouillon (Sure, kube-ops#3394). Treize peuvent suivre **le même module** : une route de passerelle, un fichier OpenAPI réduit, la clé de la personne. Aucune ne demande un fork d'après ce qui est lu ici ; trois sont à décider (envoi vers l'extérieur ou identité complète). Niveau de preuve : `STATIC` pour ce qui est dans ce dépôt ; la colonne « API amont » vient de la connaissance des applications, **non relue à la source ce soir** : `NOT_PROVEN`, à confirmer module par module en lisant l'API du tag installé (comme pour Sure).

Hors de cette liste, volontairement : Vaultwarden (accès des agents au coffre : décision de po en attente), outils d'administration (Argo CD, Grafana, Proxmox, UniFi, Authentik, Optio, RHDH, Fleet, Headwind) : voie admin IA, pas assistant personnel.

## Modèle commun

Un module = une application. Il se compose de quatre fichiers : le fichier OpenAPI réduit de l'application, une route `/<module>/mcp` dans `config.yaml`, un client Authentik, des lignes du test de contrat. La personne l'ajoute dans son assistant (une connexion) et choisit **ses permissions** par la portée de la clé qu'elle crée dans l'application (lecture seule ou lecture et écriture) ; les opérations absentes de la liste du module restent refusées pour tous. Cette forme est celle de la route `budget` (kube-ops#3394). Une clé calculée sans rien coller (comme Immich ou Paperless) est possible quand l'application l'accepte sans écrire dans sa base ; sinon la clé collée sert.

## Tableau

Légende « Accès par personne » : **calculée** = la passerelle calcule la clé ; **collée** = la personne crée une clé et la colle ; **OIDC** = échange du jeton Authentik. Verdict : **prêt** (déjà relié), **module** (même module, une PR), **geste** (module plus une décision ou un geste de po), **hors défaut** (action vers l'extérieur ou identité complète : décision de po).

| Application | Aujourd'hui | Accès par personne | Lecture | Écriture | Verdict |
|---|---|---|---|---|---|
| Documents (Paperless) | proches : lecture ; écriture bornée | calculée | oui | classement, notes (pas de suppression) | prêt ; étendre la liste des écritures |
| Actualités (Miniflux) | proches : lecture ; écriture bornée | calculée | oui | lu, favori | prêt |
| Recettes (Mealie) | proches : lecture | calculée | oui | non | module : écriture (recettes, menus, courses) |
| Photos (Immich) | proches : lecture ; créer un album | calculée | oui | album seulement | module : modifier albums et métadonnées |
| Forme (SparkyFitness) | proches : lecture | calculée | oui | non | module : écriture (repas, sport, poids) |
| Fichiers (OpenCloud) | proches : textes du dossier `Agent` | OIDC | oui | non | geste : écriture dans `Agent` seulement |
| Budget (Sure) | brouillon kube-ops#3394 | collée | oui | oui, sans suppression | module en revue |
| Favoris (Karakeep) | Paul : quatre lectures | clé fixe de Paul | oui | non | module : clé collée par personne, lecture et ajout de favoris |
| Tableaux (Grist) | Paul | clé de Paul | oui | oui (lignes) | module : clé collée par personne |
| Voyages (TREK) | Paul | calculée (administrateur seul) | oui | oui | geste : comptes des proches côté TREK |
| Calendrier (RustiCal) | Paul (CalDAV) | à relire | oui | oui | geste : identifiant CalDAV par personne |
| Tâches (Vikunja) | aucun | collée (jetons à droits fins natifs) | oui | oui | module |
| Podcasts (PinePods) | aucun | collée | oui | oui | module |
| Livres (BookOrbit) | Paul (adaptateur MCP) | à relire | oui | non | module après lecture de l'API |
| Jeux rétro (RomM) | Paul (adaptateur MCP) | à relire | oui | non | module après lecture de l'API |
| Notes (SilverBullet) | Paul, Maureen | clé de la passerelle | oui | oui | prêt côté Paul ; par personne à relire |
| Films et séries (Polyfin) | aucun | à relire | oui | non | module de lecture, faible intérêt |
| Mes recommandations (`recos`) | aucun | OIDC, code à nous | oui | oui | module : API à écrire dans l'application |
| Outils PDF (Stirling), Recherche (SearXNG) | aucun | sans compte | outil | n/a | prêt : outils sans donnée de personne, un module partagé |
| Messagerie (Element/Matrix) | aucun | jeton = identité complète | oui | envoi | hors défaut : envoyer un message est un geste vers l'extérieur |
| Maison (Home Assistant) | route par personne, compte commun du foyer | compte commun | oui | oui | prêt ; clé par personne à décider |
| Publication (Postmill) | Paul | clé de Paul | oui | brouillons | hors défaut pour les proches : publier est un geste vers l'extérieur |
| Notifications (ntfy), Trilium | aucun | à relire | oui | oui | module si usage ; Trilium est mono-utilisateur (une instance par personne) |

## Ce qui est réaliste demain

1. **Socle** (ce soir, une PR) : cette page, le format du module et son gabarit de test. Rien à construire de plus : la route `budget` est le gabarit.
2. **Modules, une PR chacun**, dans l'ordre d'usage : Karakeep, Grist, Vikunja, PinePods, puis écritures de Mealie, SparkyFitness, Immich, puis BookOrbit et RomM après lecture de leur API. Chacun : fichier OpenAPI tiré de l'API publiée de l'application, liste de lecture et d'écriture sans suppression, test de contrat, guide de mise en route.
3. **Preuve d'isolement** avant toute activation : deux comptes de test par application, un objet témoin de chaque compte introuvable depuis l'autre (D-2026-12-28-03). Jamais les données de la famille. `NOT_TESTED` pour l'instant.
4. **Rien sur le nœud** entre 9 h 30 et la fin des travaux du 30/12 : les PR sont fusionnables, la synchronisation Argo suit, aucune activation ni essai réel avant.

## Limites connues

- Une clé « collée » demande 2 minutes par personne et par application. C'est le compromis tant qu'une clé calculée n'est pas possible sans écrire dans la base de l'application.
- La clé d'une application reste chez le connecteur de la personne (exception déjà acceptée pour `recettes`). Une fuite se règle en supprimant la clé dans l'application.
- La liste des opérations est un plafond posé par la passerelle. La portée de la clé de la personne est un second plafond, côté application.
