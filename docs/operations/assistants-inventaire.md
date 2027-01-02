# Inventaire : l'assistant de chaque personne dans les applications auto-hébergées

**Conclusion.** Sur 20 applications personnelles, 6 sont reliées en lecture (kube-ops, certaines avec une écriture bornée). Cinq modules sont préparés en brouillon : Sure (#3394, fusionné), puis Karakeep, Grist, Vikunja et PinePods, fusionnés avec BookOrbit, RomM, Mealie et Immich (#3405). Aucune application ne demande un fork d'après ce qui est lu à la source. Aucune des applications lues n'accepte le jeton Authentik sur son API (Karakeep, Grist, Vikunja, PinePods, Mealie, Miniflux, Sure, RomM, Immich, Home Assistant : prouvé « non » au tag installé ; seule OpenCloud passe, par échange de jeton). Donc un geste par application pour les clés collées, zéro pour les clés calculées. Niveau de preuve : `STATIC`. Rien n'est déployé : `NOT_TESTED`.

Hors de cette liste, volontairement : Vaultwarden (déjà décidé, PRD-231 et D-2026-12-25-06 : collection « Agent » choisie par la personne ; suivi dans le fil « Partager des secrets choisis avec son agent »), outils d'administration (Argo CD, Grafana, Proxmox, UniFi, Authentik, Optio, RHDH, Fleet, Headwind) : voie admin IA, pas assistant personnel.

## Modèle commun

Un module = une application. Il se compose de quatre fichiers : le fichier OpenAPI réduit de l'application, une route `/<module>/mcp` dans `config.yaml`, un client Authentik, des lignes du test de contrat. La personne l'ajoute dans son assistant (une connexion) et choisit **ses permissions** par la portée de la clé qu'elle crée dans l'application (lecture seule ou lecture et écriture) ; les opérations absentes de la liste du module restent refusées pour tous. Cette forme est celle de la route `budget` (kube-ops#3394). Une clé calculée sans rien coller (comme Immich ou Paperless) est possible quand l'application l'accepte sans écrire dans sa base ; sinon la clé collée sert.

## Tableau

Légende « Accès par personne » : **calculée** = la passerelle calcule la clé ; **collée** = la personne crée une clé et la colle ; **OIDC** = échange du jeton Authentik. Verdict : **prêt** (déjà relié), **module** (même module, une PR), **geste** (module plus une décision ou un geste de po), **hors défaut** (action vers l'extérieur ou identité complète : décision de po).

| Application | Aujourd'hui | Accès par personne | Lecture | Écriture | Verdict |
|---|---|---|---|---|---|
| Documents (Paperless) | proches : lecture (route `famille-demandes`, portée `documents`, #3328) ; écriture bornée (route `modifier`, #3335) | calculée | oui | classement, notes (pas de suppression) | sans geste ; étendre la liste des écritures |
| Actualités (Miniflux) | proches : lecture (route `famille-demandes`, portée `actualites`, #3329) ; écriture bornée (route `modifier`, #3335) | calculée | oui | lu, favori | sans geste |
| Recettes (Mealie) | proches : lecture | calculée | oui | non | module : écriture (recettes, menus, courses) |
| Photos (Immich) | proches : lecture ; créer un album | calculée | oui | album seulement | module : modifier albums et métadonnées |
| Forme (SparkyFitness) | proches : lecture | calculée | oui | non | module : écriture (repas, sport, poids) |
| Fichiers (OpenCloud) | proches : textes du dossier `Agent` | OIDC | oui | non | geste : écriture dans `Agent` seulement |
| Budget (Sure) | brouillon kube-ops#3394 | collée | oui | oui, sans suppression | module en brouillon (#3394) |
| Favoris (Karakeep) | Paul : quatre lectures | clé fixe de Paul | oui | non | module en brouillon (#3396) |
| Tableaux (Grist) | Paul | clé de Paul | oui | oui (lignes) | module en brouillon (#3396) |
| Voyages (TREK) | Paul (`paul-agent`) et proches (route `voyages`, kube-ops#3438, fusionnée 30/12) | calculée par compte (`trekoa_`, conteneur `cle-assistant`) | oui | oui, jours et notes, sans suppression | sans geste ; essai à deux comptes `NOT_TESTED` |
| Cap (Orilue) | Paul et proches (route `orilue`) ; les proches attendent `proches-ouvrir` | OIDC, jeton échangé, délégation de 90 jours | oui | cap seulement ; carte d'accord si les outils sont sur « Demander » | sans geste ; essai `NOT_TESTED` ([orilue-mcp](orilue-mcp.md)) |
| Calendrier (RustiCal) | Paul (CalDAV) | à relire | oui | oui | geste : identifiant CalDAV par personne |
| Tâches (Vikunja) | aucun | collée (jetons à droits fins natifs) | oui | oui | module en brouillon (#3396) ; règle réseau à ajouter |
| Podcasts (PinePods) | aucun | collée | oui | oui | module en brouillon (#3396) ; règle réseau à ajouter |
| Livres (BookOrbit) | Paul (adaptateur MCP) | à relire | oui | non | module après lecture de l'API |
| Jeux rétro (RomM) | Paul (adaptateur MCP) | à relire | oui | non | module après lecture de l'API |
| Notes (SilverBullet) | Paul, Maureen | clé de la passerelle | oui | oui | retiré (PLT-1110) |
| Films et séries (Polyfin) | aucun | à relire | oui | non | module musique avec playlists proposé (#3428, non fusionné) |
| Mes recommandations (`recos`) | aucun | OIDC, code à nous | oui | oui | module : API à écrire dans l'application |
| Outils PDF (Stirling), Recherche (SearXNG) | aucun | sans compte | outil | n/a | prêt : outils sans donnée de personne, un module partagé |
| Messagerie (Element/Matrix) | aucun | jeton = identité complète | oui | envoi | décidé (D-2026-12-29-05) : lecture et brouillons seulement, sans outil d'envoi (#3427) |
| Maison (Home Assistant) | route, compte commun du foyer | commun (D-2026-12-29-04) | oui | oui | route commune `/maison-agent` (kube-ops#3425, fusionnée) ; hors portée : administration ; commandes sensibles (serrures, alarme, caméras) à lister avant mise en service |
| Publication (Postmill) | Paul | clé de Paul | oui | brouillons | décidé (D-2026-12-29-05) : brouillons seulement, sans outil de publication (#3427) |
| Notifications (ntfy), Trilium | aucun | à relire | oui | oui | module si usage ; Trilium est mono-utilisateur (une instance par personne) |

## Pour 9 h : prêt, un geste, pas possible

| Statut | Applications | Gestes restants par personne |
|---|---|---|
| **Prêt** (relié, kube-ops) | Paperless, Miniflux, Mealie, Immich, SparkyFitness (lecture ; écritures bornées pour certaines) ; OpenCloud (dossier `Agent`) ; Home Assistant (commun, #3425 fusionnée) | 0 (clé calculée) ; OpenCloud : 1 connexion |
| **Prêt à activer avec un geste** (PR en brouillon, activation après les travaux et l'essai à deux comptes) | Sure, Karakeep, Grist, Vikunja, PinePods | 1 par application : créer sa clé, la coller dans son connecteur |
| **À préparer** (API à lire ou écriture à ajouter) | écritures Mealie, SparkyFitness, Immich ; BookOrbit, RomM, TREK par personne, RustiCal, `recos`, Polyfin | 0 à 1 selon l'application |
| **Brouillons seulement** | Element, Postmill (proches) | confirmation technique de la personne avant tout envoi |
| **Pas possible tel quel** | Trilium (mono-utilisateur : une instance par personne) ; jeton Authentik unique pour toutes les applications (aucune ne l'accepte) | n/a |
| **À part** | Vaultwarden (fil dédié), outils d'administration | n/a |

Aller à **un seul geste par personne** pour tout : seule la clé calculée par la passerelle le permet (modèle Paperless, Immich), mais elle demande d'inscrire la clé dans la base de chaque application par une tâche à rôle borné et touche des politiques réseau réservées. Coût élevé par application : à faire pour les applications d'usage quotidien, pas pour toutes.

## Ce qui est réaliste demain

1. **Socle** (ce soir, une PR) : cette page, le format du module et son gabarit de test. Rien à construire de plus : la route `budget` est le gabarit.
2. **Modules, une PR chacun**, dans l'ordre d'usage : Karakeep, Grist, Vikunja, PinePods, puis écritures de Mealie, SparkyFitness, Immich, puis BookOrbit et RomM après lecture de leur API. Chacun : fichier OpenAPI tiré de l'API publiée de l'application, liste de lecture et d'écriture sans suppression, test de contrat, guide de mise en route.
3. **Preuve d'isolement** avant toute activation : deux comptes de test par application, un objet témoin de chaque compte introuvable depuis l'autre (D-2026-12-28-03). Jamais les données de la famille. `NOT_TESTED` pour l'instant.
4. **Rien sur le nœud** entre 9 h 30 et la fin des travaux du 30/12 : les PR sont fusionnables, la synchronisation Argo suit, aucune activation ni essai réel avant.

## Limites connues

- Une clé « collée » demande 2 minutes par personne et par application. C'est le compromis tant qu'une clé calculée n'est pas possible sans écrire dans la base de l'application.
- La clé d'une application reste chez le connecteur de la personne (exception déjà acceptée pour `recettes`). Une fuite se règle en supprimant la clé dans l'application.
- La liste des opérations est un plafond posé par la passerelle. La portée de la clé de la personne est un second plafond, côté application.

**Relu le 31/12/2026 (config.yaml de `main`, Argo `Synced` à `92840fac6`).** Aucune route, clé calculée ni client Authentik de Paperless, Miniflux, TREK ou Home Assistant n'a été retirée depuis leur fusion ; les lignes ci-dessus étaient seulement périmées. Preuve de service réel : `NOT_TESTED`.
