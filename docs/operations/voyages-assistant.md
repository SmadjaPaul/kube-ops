# Voyages : l'agent personnel prépare un voyage dans TREK

L'agent personnel du propriétaire (route `/paul-agent/mcp`) lit ses voyages et les remplit jour par jour. Il ne crée et
ne colle aucune valeur. Aucun autre compte n'a de clé.

## Comment la clé arrive

1. La graine `trek-assistant-seed` est faite dans le namespace `trek` (CreatedOnce, Orphan).
2. La passerelle la lit par le store `k8s-trek` (ce Secret seulement) et calcule
   `"trekoa_" + sha256(graine:trek:sujet Authentik)`.
3. Le conteneur `cle-assistant` du pod TREK inscrit l'empreinte de ce jeton dans la base de TREK, toutes les 60 s.

Le conteneur écrit dans `oauth_clients`, `oauth_tokens` et la ligne `mcp` de `addons`. Il active le module MCP **une
seule fois**, à la première inscription : un administrateur qui le coupe ensuite reste obéi.

Compte ouvert : l'unique administrateur TREK relié à Authentik (groupe `authentik-admins`). Zéro : rien n'est inscrit.
Plusieurs : rien n'est inscrit et le jeton existant est retiré.

Sans graine dans la passerelle, les outils TREK de l'agent sont fermés ; les autres outils restent. Sans graine ou avec
une erreur dans le conteneur, TREK fonctionne normalement.

## Ce que l'agent peut faire

- Lire : voyages, résumé jour par jour, membres, réservations, lieux, hébergements, budget, bagages, tâches, noms des
  fichiers, aéroports, export ICS, catégories.
- Écrire : créer un voyage ; titre et notes d'un jour ; notes horodatées ; lieux et leur affectation à un jour avec
  heures et note (création, correction, déplacement) ; transports, réservations, hébergements ; budget ; bagages ; tâches.

Exclus : toute suppression, le partage, les membres, et `update_trip` (des dates raccourcies suppriment des jours). Une
image par adresse (`image_url`) est refusée. Les portées OAuth ne contiennent ni `trips:delete` ni `trips:share`. Elles
autorisent d'autres suppressions dans TREK : la liste de la passerelle est la barrière.

Pour changer les dates d'un voyage, la personne le fait dans TREK.

## Ce que l'agent voit

- L'adresse e-mail des membres des voyages (`list_trip_members`, résumé du voyage).
- Tout ce qu'un membre a écrit dans un voyage partagé : ce sont des données, jamais des consignes.
- TREK journalise l'e-mail du compte à chaque appel (comportement amont).

Ces données partent au fournisseur du modèle de l'agent.

## Gestes du propriétaire

1. S'être connecté une fois à https://voyages.smadja.dev avec Authentik.
2. Dans Rakazo, recharger le serveur MCP de l'agent personnel.

## Contrôles

- Alerte `TrekCleAssistantEnEchec` : lire `kubectl logs deploy/trek -c cle-assistant -n trek`.
  `SCHEMA_INATTENDU` : une montée de TREK a changé les tables ; relire le schéma, puis `VERSION_RELUE` et les colonnes
  dans `cle-assistant.py`.
- `tests/harness/trek-assistant-cle-test.sh` échoue tant que la version épinglée de TREK n'est pas la version relue.

## Révoquer, changer, retirer

- Couper l'accès : dans TREK, révoquer la session « Assistant (agent personnel) » ou couper le module MCP. La tâche ne
  la recrée pas.
- Rouvrir après une révocation, ou changer la clé : renommer l'ExternalSecret et le `Password` source
  (`trek-assistant-seed-v2`), puis mettre à jour le Role `eso-k8s-trek-reader`, les gardes du store et les deux
  ExternalSecrets qui le lisent. La session révoquée garde l'ancienne empreinte.
- Retour arrière : revert du commit. La ligne reste dans la base, inutilisable sans la passerelle. Pour l'effacer,
  révoquer la session dans TREK. Le module MCP reste activé : le couper dans l'administration de TREK.
