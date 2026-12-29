# Modèle d'accès des assistants des utilisateurs

**Conclusion.** L'assistant de chaque personne agit avec l'identité de cette personne, lit et écrit dans ses applications, et ne voit jamais les données d'une autre. Le modèle existe déjà pour Paperless, Miniflux, Mealie, Immich, SparkyFitness et OpenCloud ([assistants-acces.md](assistants-acces.md)). Il manque pour Sure, TREK et Karakeep, et l'écriture reste trop limitée. Niveau de preuve : `STATIC` (lecture du dépôt et du journal). Aucun droit n'est changé par cette page : **activation `NOT_TESTED`, accord de po requis** (section « Accord à donner »).

## Ce qui va dans le sens de po

- D-2026-12-28-03 : connexions communes, clé calculée par personne, aucune clé à coller, écriture offerte aux proches.
- Chaque personne a son foyer Sure (première connexion Authentik) ; Paperless, Miniflux, Immich, SparkyFitness et Mealie séparent déjà les personnes par la clé calculée.
- TREK a déjà sa clé calculée par personne (`trekoa_`, graine `trek`).

## Ce qui le contredit

| Point | Source | Écart |
|---|---|---|
| Sure : lecture seule, `paul-agent` seul | D-2026-12-25-02 (« hors de ce point : Sure »), D-2026-12-28-03 (« Exclus : Sure »), `sure/README.md` | Le serveur MCP de Sure (0.7.5-hotfix.3) lit un seul jeton global et un seul e-mail : un seul utilisateur possible. |
| TREK et Karakeep : « aucun assistant d'un proche n'y accède » | D-2026-12-28-03 point 5 | L'ouverture `family` est faite côté application, pas côté assistant. TREK n'ouvre sa clé qu'à l'unique administrateur. Karakeep n'a qu'une clé fixe de Paul. |
| Écriture « à part », éteinte tant que la personne n'ajoute pas la connexion | D-2026-12-28-03 | po veut l'écriture ouverte par défaut. |
| Lecture seule pour Mealie, Immich (albums seuls), SparkyFitness, OpenCloud | `assistants-acces.md` | po veut modifier, pas seulement lire. |
| « Un agent de proche ne lit pas ses comptes bancaires » | `docs/guides-applications/sure-boursobank.md` (kube-ops#3388, brouillon) | À corriger après activation de Sure : l'agent lit et modifie le budget, jamais l'identifiant bancaire. |

## Qui y accède aujourd'hui

| Application | Agent de po | Agent d'un proche | Identité | Manque |
|---|---|---|---|---|
| Paperless | lecture, écriture | lecture ; écriture bornée (connexion à part) | clé calculée, sujet signé | écriture éteinte par défaut |
| Miniflux | lecture, écriture | idem | clé calculée | idem |
| Mealie | lecture | lecture | clé calculée | écriture (recettes, menus, courses) |
| Immich | lecture | lecture sans images ; créer un album | clé calculée (deux) | modifier albums et métadonnées |
| SparkyFitness | lecture, écriture | lecture seule | clé calculée | écriture |
| OpenCloud | lecture, écriture bornée | lecture des textes du dossier `Agent` (essai) | échange du jeton Authentik | écriture |
| TREK | lecture, écriture | aucun | clé calculée (administrateur seul) | clés des proches, route `family` |
| Karakeep | 4 lectures | aucun | clé fixe de Paul | une clé par personne |
| Sure | lecture | aucun | jeton global + e-mail de Paul | clé par personne, écriture |
| Home Assistant | lecture, écriture | route par personne (Maureen) | compte commun `agent-maison` | à garder tel quel |
| Grist, agenda, courriel, SilverBullet, recos | Paul | aucun | clés de Paul | hors périmètre : aucune demande d'usage |

## Modèle unique

1. **Identité.** Authentik signe le sujet et l'adresse de la personne. La passerelle en tire la clé de **cette** application pour **cette** personne : graine du cluster + sujet signé. L'assistant ne voit jamais la clé. C'est le seul mécanisme à étendre ; pas de route par personne.
2. **Isolement.** L'application applique les droits du compte de la personne. Un compte administrateur de l'application est exclu, sauf accord de po (Photos l'est déjà). Une personne sans compte dans l'application n'a pas de clé : la clé est inscrite à sa première connexion.
3. **Écriture ouverte par défaut.** Le premier guide propose **ensemble** « Mes applications » (lecture) et « Modifier mes applications » (écriture courante : créer et changer). La personne peut retirer l'une ou l'autre. Aucune clé à coller. Le changement est de la configuration d'accueil, pas de la passerelle.
4. **Gestes irréversibles.** Suppression, partage, envoi, paiement : absents par défaut (D-2026-12-07-09). Si po les veut, ils vont dans une troisième connexion « Supprimer dans mes applications », un élément par appel, avec l'approbation de la personne à chaque appel dans Rakazo. La passerelle ne peut pas demander la confirmation elle-même ; en mode « Auto » de Rakazo, la confirmation disparaît. La connexion à part est donc la seule garde qui tient (risque inscrit dans D-2026-12-28-03).
5. **Banques et identifiants.** La personne se connecte elle-même à sa banque. Aucun outil ne reçoit ni ne rend un identifiant bancaire, une clé privée ou un certificat Enable Banking.
6. **Couper.** Comme aujourd'hui : la personne retire la connexion ; ou Authentik retire consentement et jetons (5 minutes) ; ou une PR retire la cible.

## Sure, premier cas

**Pourquoi un seul utilisateur aujourd'hui.** Le MCP de Sure 0.7.5-hotfix.3 s'authentifie avec `MCP_API_TOKEN` et `MCP_USER_EMAIL` : un jeton, un compte (`NOT_PROVEN` pour cette version exacte ; la branche `main` de Sure accepte aussi des jetons OAuth par utilisateur).

**Solution la plus simple, par ordre.**

1. Monter Sure en 0.7.6 ou plus. C'est déjà nécessaire : le correctif 4043 (clé Enable Banking lisible par les membres d'un foyer) y est. Tant que ce n'est pas fait, personne ne partage un foyer.
2. Sure a une clé d'API **par utilisateur** (`ApiKey`, portée `read` ou `read_write`, valeur chiffrée). Une tâche planifiée comme `immich-assistant` inscrit, pour chaque compte `family`, la clé `sha256(graine:sure:sujet)` avec la portée `read_write`. Elle ignore les administrateurs. Une graine `sure` s'ajoute aux graines existantes (`assistant-seed-slots.yaml`).
3. La passerelle appelle l'API REST de Sure (`/api/v1`) avec cette clé, par une cible OpenAPI réduite, comme Mealie. Le MCP intégré reste pour `paul-agent` jusqu'à ce que sa cible bascule à son tour.
4. Les deux connexions ci-dessus s'étendent à Sure.

**Droits à valider par po.**

| | Outils |
|---|---|
| Lecture | comptes, soldes, transactions, récurrentes, catégories, étiquettes, commerçants, bilan, revenus et dépenses |
| Écriture courante | créer et modifier : transactions, catégories, étiquettes, commerçants ; créer un compte manuel |
| Absent | supprimer (compte, transaction, foyer), inviter ou retirer un membre, réglages Enable Banking et clés, import de fichier (à rediscuter), données d'un autre foyer |

**Limites.** L'API de Sure n'a pas été lue dans la version installée : `NOT_PROVEN`. Aucun essai à deux comptes : `NOT_TESTED`. Ce que l'assistant lit part chez le fournisseur du modèle : l'accord de la personne reste demandé avant de relier ses données (D-2026-12-25-02).

## Ordre proposé (sans développement inutile)

1. Sure : montée de version (kube-ops), puis tâche d'inscription, cible, règles, accueil, test de contrat. Une PR.
2. Écriture par défaut dans le guide d'accueil (`accueil.json`). Une PR.
3. TREK pour les proches, puis Karakeep (une clé par personne), seulement quand une personne les utilise.
4. Mealie, SparkyFitness, OpenCloud : écriture, application par application, à la demande.

Rien de ceci n'est activé le 30/12 à 10 h (créneau du nœud).

## Accord à donner (po)

- Écriture offerte par défaut avec la lecture (point 3).
- Suppression : absente, ou connexion à part avec approbation à chaque appel (point 4).
- Droits Sure du tableau ci-dessus.
- Fin de l'exclusion de Sure dans D-2026-12-25-02 et D-2026-12-28-03 : une entrée du journal dans homelab-infra, à écrire après l'accord.
