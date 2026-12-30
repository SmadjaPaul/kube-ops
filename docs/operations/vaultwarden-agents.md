# Coffre de mots de passe et agents : état réel, deux usages, parcours libre-service

PRD-231, PRD-235, PRD-134. Niveau de preuve : `STATIC` pour l'état du dépôt et de Linear (lu le 29/12/2026), `RUNTIME` local
pour l'inventaire (copie de Vaultwarden 1.38.0, comptes jetables), `NOT_TESTED` en service. Rien n'est déployé par cette page.

**Conclusion.** Aucun agent ne lit le coffre aujourd'hui : le coffre marche (en service sur OKE), Rakazo v0.43.0 est en service,
mais la liaison entre les deux n'existe pas (pas de `RAKAZO_CREDENTIAL_PROVIDER_ORIGINS`, pas de passerelle, navigateur de
l'agent éteint). Il faut deux usages distincts. **Se connecter à un site** (valeur secrète tapée dans un navigateur) attend le
navigateur isolé (PLT-1114, Talos). **Connaître des informations non secrètes** que la personne choisit de partager (noms des
sites, identifiant, adresse) peut marcher sans navigateur : un adaptateur en lecture seule, dont la liste de champs est fermée,
sert l'inventaire de la collection `Agent/<prénom>` de la personne. Prouvé en local ; le parcours de la personne tient en un
geste : mettre une entrée dans sa collection, ou l'en retirer.

## État de chaque maillon

| Maillon | État | Preuve |
|---|---|---|
| Coffre Vaultwarden 1.38.0 sur OKE | en service, ouvert aux groupes `family`, `friends`, `professional`, `authentik-admins` ; `/alive` 200, `/admin` 404 (29/12) | `RUNTIME` ; PRD-231, D-2026-12-26-07 |
| Restauration de la base | PASS le 26/12. Relecture d'un élément chiffré sur copie restaurée : non cochée (`COFFRE_RELU`) | PRD-231, `vaultwarden.md` |
| Compte de test, lecture hors ligne, double authentification | à faire par une personne ; Paul utilise déjà le coffre | PRD-231 (comm. du 27/12) |
| Rakazo v0.43.0 | en service depuis le 25/12 (PLT-1109, Done) | `RUNTIME` |
| Coffre natif de Rakazo (clés d'API, cartes) | PASS en essai local (25/12), pas rejoué sur `ai.smadja.dev` | PRD-231 |
| Liaison Vaultwarden de Rakazo (`ecp1`) | **non posée** : ni origine autorisée, ni passerelle, ni appairage | `rakazo/configmap.yaml` |
| Navigateur de l'agent (`SANDBOX_PROVIDER`) | **`none`** ; gVisor présent sur le nœud, Chrome sous gVisor `NOT_PROVEN`, montée Talos à faire avec Paul (PLT-1114) | PLT-1114, 29/12 |
| Inventaire non secret (cette page) | adaptateur écrit, essais locaux PASS, non déployé | `RUNTIME` local |

La note de coordination disait que la liaison « attendait Rakazo v0.43.0 ». C'est fait. Elle attend maintenant le navigateur
(pour les connexions) et un compte de lecture (pour tout), voir plus bas.

## Ce que la liaison Rakazo fait, et ne fait pas

Source : `docs/external-credentials.md` et `examples/vaultwarden-credential-provider` de Rakazo (licence Apache-2.0, lue le
29/12 ; la réserve « licence non prouvée » est levée).

- Elle sert **un seul usage** : remplir un identifiant et un code dans le navigateur de l'agent (`fill_secret`, `fill_code`).
  Sans navigateur, elle ne sert à rien d'autre que lister.
- Le catalogue qu'elle montre à l'agent contient titre, sites et noms de champs. **Jamais l'identifiant ni l'adresse e-mail** :
  elle ne peut donc pas nourrir le radar.
- Une passerelle ne sert qu'**une personne** (un appairage, une clé) et tourne avec la CLI `bw` déverrouillée : un compte
  Vaultwarden dédié par personne, un pod par personne, et le secret de déverrouillage dans Doppler. L'appairage se fait en
  collant une chaîne `ecp1.…` dans le terminal de la passerelle (geste de l'administrateur).
- Le mode `share` laisse la **personne** choisir la collection et les agents dans Rakazo (Réglages, Coffre, Fournisseurs).
  C'est la partie libre-service de la voie native. La valeur reste lisible par tout agent qui exécute des commandes sur
  l'ordinateur de l'agent (limite écrite par l'éditeur) : retirer `shell` aide, l'effet est à prouver.
- La passerelle ne rend pas les cartes. Les cartes passent par le coffre de Rakazo (D-2026-12-28-02).

## Usage 2, sans navigateur : l'inventaire

`k8s/optional/vaultwarden-agent/inventaire.mjs` (Node 24, aucune dépendance, hors Argo CD). Il rend, pour une personne :
`nom`, `sites` (noms d'hôte seulement), `identifiant` (sauf choix contraire), `partage`, `modifie`, `ref` (pseudonyme stable).
La liste est **fermée** : mot de passe, code à usage unique, note, champ personnalisé, carte, identité, pièce jointe, chemin
et paramètres d'adresse sont jetés avant la réponse. Aucune route n'écrit.

Ce que la personne choisit, avec ses applications Bitwarden habituelles :

| Geste | Effet |
|---|---|
| Mettre une entrée dans la collection `Agent/<prénom>` | l'agent la voit, dans les 6 s |
| Retirer l'entrée de la collection (ou la mettre à la corbeille) | l'agent ne la voit plus |
| Champ personnalisé `agent` = `site` | nom et site seulement, sans l'identifiant |
| Champ personnalisé `agent` = `non` | entrée masquée, elle reste dans la collection |
| Couper la connexion dans Rakazo | l'agent n'a plus accès (jeton de 5 min) |

Raccord à la passerelle MCP, même mécanisme que Photos, Santé ou Fichiers ([assistants-acces.md](assistants-acces.md)) :
connexion « Mon coffre » `/coffre/mcp`, client Authentik `mcp-coffre`, portée `coffre` acceptée par la personne, clé calculée
`sha256(graine:coffre:sujet)` (l'adaptateur la reçoit, jamais l'agent), une seule lecture `GET /v1/inventaire`. Fichiers à
toucher, dans l'ordre : blueprint Authentik et inventaire des objets, graine `coffre` (`assistant-seed-slots.yaml`), cible
OpenAPI et règles (`config.yaml`), politique réseau, `accueil.json` et sa copie, test de contrat. **Non fait** : c'est un nouvel
accès d'assistant, il demande l'accord de po (`assistants-acces.md`, « Ajouter un accès »).

### Preuves locales

`preuve/preuve-locale.mjs` (rejouable, comptes jetables, `127.0.0.1`) : Vaultwarden 1.38.0 compilé depuis le tag, réglages du
service (inscription et invitations fermées), CLI Bitwarden. Résultat du 29/12/2026, `PREUVE_LOCALE=PASS` :

- PASS un nouveau compte est refusé (400) ;
- PASS une organisation peut inviter un compte **existant** malgré `INVITATIONS_ALLOWED=false` ; une adresse sans compte est
  refusée (« User does not exist ») ;
- PASS le compte de lecture, membre de l'organisation, ne voit que les collections `Agent/*` : ni la collection hors
  `Agent`, ni l'élément privé d'une personne ;
- PASS chaque personne ne voit que sa collection ; un mot de passe, un code, une note, un champ, une adresse complète
  témoins ne sortent jamais ; sans clé ou avec une clé inconnue : 401 ;
- PASS retrait et ajout d'une entrée visibles en moins de 6 s ;
- 7 essais unitaires (`node --test inventaire.test.mjs`).

`NOT_TESTED` : Authentik et le SSO, Cloudflare devant le coffre, la connexion `--apikey` du compte de lecture, la passerelle
MCP (binaire agentgateway), l'isolement avec une vraie deuxième personne, tout ce qui touche le service réel.

## Ce qui bloque, et ce qu'il faut décider

1. **Un compte de lecture n'existe pas et ne peut pas se créer.** L'inscription directe est fermée et l'entrée se fait par
   Authentik, dont le groupe d'accès exclut « un compte de service ou d'agent » (D-2026-12-26-07). Il faut l'un des deux :
   (a) un utilisateur Authentik ordinaire `agent-coffre` dans un des quatre groupes, première connexion par SSO, puis un mot de
   passe maître posé dans Doppler ; (b) ouvrir un instant l'inscription ou l'administration. Recommandation : (a).
   Cela amende D-2026-12-26-07 : **choix de po**.
2. **Une organisation Vaultwarden « Famille »**, créée par Paul dans le coffre web (la CLI ne sait pas la créer), avec une
   collection `Agent/<prénom>` par personne : la personne peut modifier, le compte de lecture est en lecture seule. Ensuite,
   par personne, **un geste de Paul** : inviter le compte existant, le confirmer (`bw confirm org-member`, depuis son
   terminal déverrouillé). Un robot ne peut pas le faire : la confirmation exige la clé privée du propriétaire.
   Le propriétaire de l'organisation peut techniquement lire les entrées d'une collection : à dire aux personnes, avec la
   phrase « ce que tu mets dans Agent, Paul et ton agent peuvent le lire ».
3. **Un seul compte de lecture pour l'inventaire**, contre un compte par personne. Recommandation : un seul pour l'inventaire,
   car la sortie est projetée et ne contient pas de secret ; un compte par personne pour la voie native, car celle-ci rend
   des mots de passe. Limite : l'adaptateur déchiffre aussi les mots de passe de toutes les collections `Agent/*` (la CLI les
   rend ; elle ne sait pas les masquer). Quiconque prend le contrôle de son pod lit toutes ces collections, pas les coffres
   privés. Les comptes mis dans `Agent/*` sont ceux que la personne accepte de laisser utiliser.
4. **Où tourne l'adaptateur.** Un pod de plus. OKE n'a plus de place de pod (D-2026-12-25-06) : sur le homelab, qui joint le
   coffre par son adresse publique. Pas avant la fin des travaux du 30/12.
5. **Le navigateur** (PLT-1114 : montée de Talos avec Paul, Chrome sous gVisor) pour toute connexion à un site.
6. **Écriture : proposée, non construite.** Faire renouveler un mot de passe par un agent est une écriture dans le coffre.
   Elle exigerait un compte en écriture sur la collection, une approbation de la personne à chaque renouvellement, un
   journal, et le niveau `rw` de la passerelle Rakazo (qui ne s'applique qu'à une collection désignée). À décider après le
   navigateur et après l'inventaire.

## Pour le radar (PRD-235) et les courtiers (PRD-134)

L'inventaire donne au radar les **noms de sites** et, si la personne le permet, **l'identifiant ou l'adresse** de chaque
compte : de quoi croiser avec le catalogue public des fuites de HIBP sans rien envoyer à un tiers et sans mot de passe.
Les adresses que la personne veut surveiller viennent de ses entrées (`identifiant`) ; elle les retire ou les masque
(`agent` = `non`) quand elle veut. Les courtiers (PRD-134) reçoivent la liste de sites connus pour cibler les demandes de
suppression. Dans les deux cas : lecture par la même connexion « Mon coffre », même accord de la personne, rien envoyé hors
de la plateforme avant sa confirmation. Le renouvellement d'un mot de passe exposé (étape 4 de PRD-134) reste la décision de
droits non prise : voir le point 6.

## Retour arrière

Aucune mise en service ici. Retirer `k8s/optional/vaultwarden-agent/` et cette page suffit. Après mise en service : couper
la connexion (PR qui retire la cible), puis retirer le compte de lecture de l'organisation.
