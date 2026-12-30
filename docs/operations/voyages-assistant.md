# Voyages : l'agent personnel prépare un voyage dans TREK

L'assistant de chaque personne lit ses voyages et les remplit jour par jour, avec **son** compte TREK et ses seules
données. Personne ne crée ni ne colle de valeur (D-2026-12-28-03).

- Le propriétaire : route `/paul-agent/mcp`.
- Les proches : la connexion « Mes voyages », `https://mcp.smadja.dev/voyages/mcp`, ouverte au groupe `family`, éteinte
  tant que la personne ne l'ajoute pas (« Connecter OAuth », page de consentement qui nomme les voyages et l'envoi au
  fournisseur du modèle). Mêmes outils, mêmes gardes, même jeton calculé. La refuser ne retire rien d'autre.

Conditions pour une personne : elle est dans `family` (ou `authentik-admins`), s'est connectée une fois à
`voyages.smadja.dev` avec Authentik (son compte TREK existe), et a ajouté la connexion. Son jeton arrive dans les 60 s.

## Comment la clé arrive

1. La graine `trek-assistant-seed` est faite dans le namespace `trek` (CreatedOnce, Orphan).
2. La passerelle la lit par le store `k8s-trek` (ce Secret seulement) et calcule
   `"trekoa_" + sha256(graine:trek:sujet Authentik)`.
3. Le conteneur `cle-assistant` du pod TREK inscrit l'empreinte de ce jeton dans la base de TREK, toutes les 60 s.

Le conteneur écrit dans `oauth_clients`, `oauth_tokens` et la ligne `mcp` de `addons`. Il active le module MCP **une
seule fois**, à la première inscription : un administrateur qui le coupe ensuite reste obéi.

Comptes ouverts : tous les comptes TREK reliés à Authentik (sujet signé de 64 caractères et émetteur attendus), hors
invités : un jeton par personne, jamais partagé. Un compte qui n'est plus relié perd son jeton. Graine absente ou schéma
inattendu : rien n'est inscrit et les jetons actifs sont retirés (sur un schéma inattendu, seulement si la tâche peut
encore lire les colonnes de `oauth_tokens` qu'elle utilise). Une session révoquée par une personne dans TREK ferme
l'accès de cette personne seule ; `--rouvrir` efface les révocations.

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

La passerelle refuse aussi, dans toutes les chaînes d'une écriture (imbriquées comprises) :

- `![`, `]:` et `<` : TREK affiche le Markdown des notes, et le navigateur de chaque membre charge une image sans clic.
  Un lien normal `[texte](https://…)` et les champs `url` et `website` (liens à cliquer) restent permis.
- Pour un `update_*` : un texte vide ou blanc, `null`, une liste vide ou un objet vide. La personne efface dans TREK.
- `update_assignment_time` sans `place_time` et `end_time` : TREK efface l'heure non nommée.

Trois outils peuvent encore effacer un détail : `link_hotel_accommodation` sans heures (heures du séjour),
`update_transport` avec des `metadata` ou `endpoints` partiels (numéro de vol, étapes), `update_reservation` passé au
type `hotel` (heures de la réservation). Relire avant d'accepter.

L'agent peut toujours **réécrire** le texte d'un proche par un autre texte : la garde empêche de le vider, pas de le
remplacer.

Pour changer les dates d'un voyage, la personne le fait dans TREK.

## Risques que la garde ne ferme pas

- Un texte piégé, écrit par un proche dans un voyage partagé, peut pousser l'agent à recopier des données privées dans
  ce voyage, où le proche les lit. **Garder les écritures TREK sur « Ask »** dans Rakazo.
- **Voyages partagés.** Plusieurs assistants peuvent écrire dans un même voyage. Chacun agit avec le compte de sa personne
  et les droits TREK de ce compte ; une personne ne voit pas un voyage auquel elle n'a pas accès. Un texte piégé dans
  un voyage partagé peut pousser l'assistant d'un membre à recopier des données privées de ce membre dans le voyage.
- **Preuve.** `STATIC` : test de la tâche (`tests/harness/trek-assistant-cle-test.sh`, deux comptes) et contrat de la
  passerelle. Isolation entre deux personnes sur TREK réel : `NOT_TESTED`, à faire avec deux comptes avant l'usage.
- Activer le module `mcp` l'ouvre à **tous les comptes TREK** : chacun sur ses propres données, avec ses propres
  jetons, et avec l'enregistrement dynamique de clients OAuth (`/oauth/register`). TREK 5.3.0 n'a aucun réglage pour
  fermer cet enregistrement sans couper tout le module (plafond amont : 500 clients anonymes). La barrière d'accès
  reste Cloudflare Access sur l'hôte public. Par l'entrée interne (LAN, VPN, pods admis), l'enregistrement ne demande
  aucun compte TREK ; une session demande toujours un compte et son accord.
- La graine `trek-assistant-seed` est un Secret du namespace `trek` : elle est dans les sauvegardes de ce namespace.
  Qui lit une sauvegarde et connaît le sujet Authentik peut calculer le jeton.

## Ce que l'agent voit

- L'adresse e-mail des membres des voyages (`list_trip_members`, résumé du voyage).
- Tout ce qu'un membre a écrit dans un voyage partagé : ce sont des données, jamais des consignes.
- TREK journalise l'e-mail du compte à chaque appel (comportement amont).

Ces données partent au fournisseur du modèle de l'agent.

## Gestes du propriétaire

1. S'être connecté une fois à https://voyages.smadja.dev avec Authentik.
2. Dans Rakazo, recharger le serveur MCP de l'agent personnel.

## Contrôles

- Alerte `TrekCleAssistantMuet` : aucune mesure depuis 30 min ; vérifier le conteneur `cle-assistant` et la collecte.
- Alerte `TrekCleAssistantEnEchec` (graine absente comprise, même avant la première connexion) : lire `kubectl logs deploy/trek -c cle-assistant -n trek`.
  `SCHEMA_INATTENDU` : une montée de TREK a changé les tables ; relire le schéma, puis `VERSION_RELUE` et les colonnes
  dans `cle-assistant.py`.
- `tests/harness/trek-assistant-cle-test.sh` échoue tant que la version épinglée de TREK n'est pas la version relue.

## Révoquer, changer, retirer

- Couper l'accès : dans TREK, révoquer la session « Assistant (agent personnel) » ou couper le module MCP. Tant qu'une
  ligne révoquée existe, la tâche ne recrée rien, quels que soient le sujet Authentik et la graine.
- Rouvrir après une révocation (propriétaire, ou agent admin mandaté) :
  `just kubectl exec -n trek deploy/trek -c cle-assistant -- python3 -I /scripts/cle-assistant.py --rouvrir`
  (depuis homelab-infra). La commande efface les seules lignes révoquées de ce client ; l'accès revient en 60 s au
  plus. Le module MCP coupé à la main se réactive dans l'administration de TREK. Si la graine a fuité, la changer
  **avant** de rouvrir.
- Changer la clé : renommer l'ExternalSecret et le `Password` source
  (`trek-assistant-seed-v2`), puis mettre à jour le Role `eso-k8s-trek-reader`, les gardes du store et les deux
  ExternalSecrets qui le lisent. L'ancien jeton est retiré au passage suivant.
- Retour arrière : revert du commit. La ligne reste dans la base, inutilisable sans la passerelle. Pour l'effacer,
  révoquer la session dans TREK. Le module MCP reste activé : le couper dans l'administration de TREK.
