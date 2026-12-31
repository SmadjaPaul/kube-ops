# Mise en service des modules des assistants (après les travaux du 30/12)

**Conclusion.** Rien n'est actif tant que la pile n'est pas fusionnée. Ordre : fusionner la pile, essai à deux comptes de test par module, puis ouvrir aux personnes une application à la fois. Niveau de preuve actuel : `STATIC`. Décisions : D-2026-12-29-03 (modèle) et D-2026-12-29-05 (Home Assistant, Element, Postmill). Modules : [assistants-modules.md](assistants-modules.md), [budget-assistant.md](budget-assistant.md).

## 1. Fusion (après les travaux, avant l'essai)

Dans cet ordre, chaque PR avec CI verte sur sa tête : #3394 (Sure, `budget`), #3396 (Karakeep, Grist, Vikunja, PinePods), #3397 (règle réseau Vikunja, PinePods, BookOrbit : accord direct de po donné le 29/12/2026), #3398 (BookOrbit, RomM), #3399 (Mealie, Immich en écriture). Argo CD applique la configuration de la passerelle ; contrôle : `mise run investigate mcp-gateway`, puis `https://mcp.smadja.dev/<module>/mcp` répond 401 sans jeton.

Vikunja est rallumé depuis le 30/12 (accord de po, #3435) : l'essai `taches` peut se faire.

## 2. Essai à deux comptes (par module, jamais des données de la famille)

Protocole complet, toutes les routes `family` et script exécutable (`tests/e2e/essai-deux-comptes.mjs`) : [assistants-essai-deux-comptes.md](assistants-essai-deux-comptes.md).

1. Créer deux comptes de test A et B dans l'application, un objet témoin dans chacun.
2. Créer une clé pour A, une pour B ; brancher un connecteur de test pour chacune.
3. `PASS` seulement si : A lit et écrit ses objets ; A ne trouve pas l'objet de B, ni par recherche ni par identifiant (Sure : `category_id`, `merchant_id`, `tag_ids` d'une transaction : identifiant du foyer B refusé) ; une opération absente de la liste (suppression) est refusée par la passerelle ; une clé d'un autre module est refusée par la garde de format.
4. Écrire le résultat dans le guide du module avec son niveau (`RUNTIME`). Un `FAIL` retire la route (PR).

## 2 bis. Essai avec les deux premières vraies personnes (Karakeep), vérification courte pour les autres

Décision relayée le 30/12/2026 : peu de tests, aucun compte fictif. La session du Mac ne peut pas ouvrir de session au nom d'un compte applicatif ; l'essai complet se fait donc avec les deux premières personnes réelles, sur **Karakeep**, l'application la mieux isolée : chaque clé n'ouvre que les favoris, listes et étiquettes de son propriétaire (lu à la source, `NOT_PROVEN` en exécution). Mealie est écartée de l'essai : elle partage les recettes au sein d'un foyer, donc deux personnes du même foyer se voient légitimement.

**Contrôles de refus** (session du Mac, sans compte, sans clé écrite dans un message) : appel sans clé refusé par la garde de la passerelle (401). La clé fausse et l'absence d'outil de suppression demandent le jeton OAuth de la personne : l'agent de po liste ses outils Karakeep et dit s'il en existe un pour supprimer. Une clé fausse ne se teste pas par l'agent (il ne choisit pas l'en-tête de son connecteur) : `NOT_TESTED` à ce stade.

**Isolement, avec po puis Maureen** : chacun crée sa clé Karakeep (étape de la section 3) et la colle dans son connecteur. Chaque agent vérifie **en lecture seule** : il liste ses listes et compte ses favoris, et le nombre doit être celui que la personne voit dans Karakeep ; po vérifie qu'aucun favori de l'autre n'apparaît, et Maureen de même. `PASS` si les deux comptes ne voient que les leurs. Rien n'est créé ni supprimé pendant l'essai. Résultat noté dans le guide (niveau `RUNTIME`), sans clé.

**Vérification courte, à l'activation des autres modules** (Sure, Grist, BookOrbit, RomM, Immich, PinePods, Mealie) : appel sans clé refusé ; clé fausse refusée ; à la première vraie clé d'une personne, la lecture ne rend que les données de son compte. Une application qui n'isole pas elle-même par clé, ou dont le module fonctionne autrement, garde l'essai complet : le signaler avant l'activation.

**Vikunja** : l'application est arrêtée volontairement ; son module reste inactif, son essai attend son retour.

## 3. Geste demandé à chaque personne (un par application)

La personne ajoute le connecteur personnalisé « Moi uniquement » à l'adresse du module, avec l'en-tête `X-Cle-Personnelle` = la clé seule, puis « Connecter OAuth ».

| Module | Adresse | Où créer la clé |
|---|---|---|
| Budget | `/budget/mcp` | aucune clé : calculée et inscrite par `sure-assistant` |
| Favoris | `/favoris/mcp` | aucune : clé `ak2_…` calculée du sujet signé, inscrite par le conteneur `cle-assistant` de Karakeep ([assistants-enrolement.md](assistants-enrolement.md)) |
| Tableaux | `/tableaux/mcp` | aucune : clé calculée du sujet signé, inscrite par le conteneur `cle-assistant` de Grist ([assistants-enrolement.md](assistants-enrolement.md)) |
| Tâches | `/taches/mcp` | aucune clé : calculée et inscrite par `vikunja-assistant` |
| Podcasts | `/podcasts/mcp` | aucune clé : calculée et inscrite par `pinepods-assistant` ; la personne accepte la portée `podcasts` |
| Livres | `/livres/mcp` | aucune : clé calculée, inscrite par `bookorbit-assistant` et convertie par `bookorbit-traducteur` |
| Jeux | `/jeux/mcp` | aucune clé : calculée et inscrite par `romm-assistant` |
| Cuisine | `/cuisine/mcp` | aucune : la personne ajoute la connexion et accepte la page de consentement |
| Galerie | `/galerie/mcp` | aucune : « Connecter OAuth » et consentement (portée `photos_edition`) ; clé « Assistant édition (Mes applications) » inscrite dans Photos par la tâche |
| Musique | `/musique/mcp` | aucune : « Connecter OAuth » et consentement (portée `musique`). Polyfin : réglage du serveur « Autoriser les applications de musique » et droit de la personne ouverts (fermés par défaut) ; voir [assistants-musique.md](assistants-musique.md) |
| Messagerie | `/messagerie/mcp` | Element : clé d'accès Matrix (voir [assistants-element-postmill.md](assistants-element-postmill.md)), lecture seule |
| Brouillons | `/brouillons/mcp` | Postmill, Réglages, clé d'API publique : brouillons seulement |

Chaque personne range sa clé dans son gestionnaire de mots de passe. Aucun outil ne reçoit d'identifiant bancaire (Sure : la personne se connecte elle-même à sa banque).

## 4. Avant d'ouvrir à une deuxième personne

- Immich : réponse par liste d'autorisation (30/12) ; la position GPS est gardée à la demande de po (carte). À vérifier en réel : ni chemin, ni nom de fichier, ni somme de contrôle.
- Grist : gardes ajoutées le 30/12 ; à vérifier en réel (refus d'une table `_grist_`, refus d'une valeur vide).
- Mealie : essai de `updateRecipe` (le PATCH remplace-t-il les listes ?).
- Sure : montée en 0.7.6 seulement pour partager un foyer ; sauvegarde récente de sa base avant.
- Home Assistant : commandes sensibles listées dans [maison-assistant.md](maison-assistant.md) ; reste à relire la liste exposée à Assist. Element et Postmill : modules `messagerie` et `brouillons` (lecture et brouillons, aucun envoi ni publication) dans [assistants-element-postmill.md](assistants-element-postmill.md).

## 5. Couper

Retirer la route du module de `config.yaml` (PR), ou la personne retire son connecteur et supprime sa clé dans l'application (effet immédiat).
