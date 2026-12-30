# Mise en service des modules des assistants (après les travaux du 30/12)

**Conclusion.** Rien n'est actif tant que la pile n'est pas fusionnée. Ordre : fusionner la pile, essai à deux comptes de test par module, puis ouvrir aux personnes une application à la fois. Niveau de preuve actuel : `STATIC`. Décisions : D-2026-12-29-03 (modèle) et D-2026-12-29-05 (Home Assistant, Element, Postmill). Modules : [assistants-modules.md](assistants-modules.md), [budget-assistant.md](budget-assistant.md).

## 1. Fusion (après les travaux, avant l'essai)

Dans cet ordre, chaque PR avec CI verte sur sa tête : #3394 (Sure, `budget`), #3396 (Karakeep, Grist, Vikunja, PinePods), #3397 (règle réseau Vikunja, PinePods, BookOrbit : accord direct de po donné le 29/12/2026), #3398 (BookOrbit, RomM), #3399 (Mealie, Immich en écriture). Argo CD applique la configuration de la passerelle ; contrôle : `mise run investigate mcp-gateway`, puis `https://mcp.smadja.dev/<module>/mcp` répond 401 sans jeton.

Le pod Vikunja est à 0 réplique : réveiller l'application avant l'essai `taches`.

## 2. Essai à deux comptes (par module, jamais des données de la famille)

1. Créer deux comptes de test A et B dans l'application, un objet témoin dans chacun.
2. Créer une clé pour A, une pour B ; brancher un connecteur de test pour chacune.
3. `PASS` seulement si : A lit et écrit ses objets ; A ne trouve pas l'objet de B, ni par recherche ni par identifiant (Sure : `category_id`, `merchant_id`, `tag_ids` d'une transaction : identifiant du foyer B refusé) ; une opération absente de la liste (suppression) est refusée par la passerelle ; une clé d'un autre module est refusée par la garde de format.
4. Écrire le résultat dans le guide du module avec son niveau (`RUNTIME`). Un `FAIL` retire la route (PR).

## 2 bis. Scénario d'essai complet (Karakeep et Mealie) et vérification courte (les autres)

Décision de po relayée le 30/12/2026 : peu de tests. L'essai complet porte sur deux applications de types différents, déjà en marche : **Karakeep** (clé `ak2_`, portées) et **Mealie** (jeton de 5 ans, droits du compte). Il prouve le mécanisme commun. Les deux applications ouvrent les comptes par Authentik (OIDC) : les deux comptes de test sont deux utilisateurs Authentik du groupe `family`, nommés `essai-a` et `essai-b`, à supprimer ensuite. Aucune clé n'est écrite dans un message, un ticket ou un journal.

**Essai complet, pour chaque application** (la session du Mac crée les comptes, les clés et les connecteurs de test) :

1. Se connecter une fois avec `essai-a` puis `essai-b` (le compte applicatif naît à la première connexion). Créer un objet témoin dans chacun (Karakeep : un favori ; Mealie : une recette).
2. Créer une clé par compte, avec les portées du guide. Brancher un connecteur de test par clé.
3. `PASS` seulement si les six contrôles passent :
   - A liste et lit son objet ; B liste et lit le sien ;
   - A ne voit pas l'objet de B (liste, recherche, lecture par identifiant) ;
   - un appel sans clé est refusé par la garde de la passerelle ;
   - un appel avec une clé fausse (bon format) est refusé par l'application ;
   - une opération de suppression est refusée (absente de la liste de la passerelle) ;
   - A crée un objet, B ne le voit pas.
4. Nettoyage : supprimer les objets témoins, les deux clés, les deux comptes applicatifs puis les deux utilisateurs Authentik. Écrire le résultat (niveau `RUNTIME`) dans le guide du module.

**Vérification courte, à l'activation des autres modules** (Sure, Grist, BookOrbit, RomM, Immich, PinePods) : appel sans clé refusé ; clé fausse refusée ; à la première vraie clé d'une personne, la lecture ne rend que les données de son compte. Une application qui n'isole pas elle-même les données par clé, ou dont le module fonctionne autrement que ces deux-là, garde l'essai complet : le signaler avant l'activation.

**Vikunja** : l'application est arrêtée volontairement ; son module reste inactif et son essai attend son retour.

## 3. Geste demandé à chaque personne (un par application)

La personne ajoute le connecteur personnalisé « Moi uniquement » à l'adresse du module, avec l'en-tête `X-Cle-Personnelle` = la clé seule, puis « Connecter OAuth ».

| Module | Adresse | Où créer la clé |
|---|---|---|
| Budget | `/budget/mcp` | Sure, Réglages, Clé d'API, lecture et écriture |
| Favoris | `/favoris/mcp` | Karakeep, Réglages, Clés d'API (portées `bookmarks`, `lists`, `tags`) |
| Tableaux | `/tableaux/mcp` | Grist, Paramètres du compte, API Key |
| Tâches | `/taches/mcp` | Vikunja, Réglages, Jetons d'API (ne pas cocher « supprimer ») |
| Podcasts | `/podcasts/mcp` | PinePods, Paramètres, clés d'API |
| Livres | `/livres/mcp` | BookOrbit, Vous, Clés d'API, lecture et écriture |
| Jeux | `/jeux/mcp` | RomM, jeton client (portées me, roms, platforms, collections, assets, roms.user) |
| Cuisine | `/cuisine/mcp` | Mealie, Profil, Jetons d'API |
| Galerie | `/galerie/mcp` | Immich, Clés d'API : `asset.read`, `album.read`, `person.read`, `asset.update`, `album.create`, `album.update`, `albumAsset.create` |

Chaque personne range sa clé dans son gestionnaire de mots de passe. Aucun outil ne reçoit d'identifiant bancaire (Sure : la personne se connecte elle-même à sa banque).

## 4. Avant d'ouvrir à une deuxième personne

- Immich : filtre de réponse pour la position GPS (`getPhoto`, `searchPhotos`).
- Grist : garde des tables `_grist_` et des cellules vides, reprise de la cible `grist`.
- Mealie : essai de `updateRecipe` (le PATCH remplace-t-il les listes ?).
- Sure : montée en 0.7.6 seulement pour partager un foyer ; sauvegarde récente de sa base avant.
- Home Assistant : lister les commandes sensibles (serrures, alarme, caméras) avant tout accès commun. Element et Postmill : confirmation technique de la personne avant envoi ou publication ; sans elle, lecture et brouillons.

## 5. Couper

Retirer la route du module de `config.yaml` (PR), ou la personne retire son connecteur et supprime sa clé dans l'application (effet immédiat).
