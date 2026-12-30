# Sure : relier son compte BoursoBank personnel

**Conclusion.** Chaque personne relie son propre compte avec **sa propre application Enable Banking**, gratuite, en
mode « production restreinte ». Compter 20 minutes la première fois, puis un renouvellement du consentement environ
tous les 90 jours. Niveau de preuve : `STATIC` (lecture de la documentation, du dépôt et de la liste publique des banques) ;
rien n'a été relié en réel : `NOT_TESTED`.

BoursoBank est dans la liste publique d'Enable Banking sous le nom « Boursorama Banque » (France, lecture des comptes et
paiements, production et bac à sable), vue le 29/12/2026. La liste ne dit pas « comptes personnels » pour cette
entrée ; un tiers la décrit « Business and Personal » et un autre projet y relie un compte personnel
([fiche](https://fintable.io/coverage/banks/France/31444409_boursorama-banque-business-and-personal),
[retour d'usage](https://github.com/Cloeille/picsou-finance/issues/664)).

## Qui fait quoi

| L'agent | La personne |
|---|---|
| Vérifie que le compte Sure existe et qu'elle est administratrice de son foyer | Crée son compte Enable Banking et son application |
| Donne l'adresse de retour exacte à enregistrer | Génère et garde la clé privée et le certificat |
| Dit chaque étape, attend « fait » | Colle l'identifiant d'application et le contenu du champ « Client Certificate » dans Sure |
| Explique les messages d'erreur | Se connecte à BoursoBank et valide dans l'application de la banque |
| Rappelle le renouvellement | Accepte ou refuse chaque consentement |

L'agent ne demande jamais l'identifiant client, le mot de passe, le code de BoursoBank, ni la clé ou le certificat. Si
la personne les colle dans la conversation, l'agent s'arrête, ne les répète pas et lui dit de les révoquer.

## Pourquoi une application par personne

- Sure crée un foyer séparé à la première connexion de chaque personne. La configuration Enable Banking est rangée
  par foyer : une personne ne peut pas utiliser celle d'une autre.
- Le mode restreint ne lit que les comptes liés à l'application, pour un usage individuel non commercial
  ([documentation](https://enablebanking.com/docs/api/linked-accounts/)). La page ne dit pas si une autre personne peut
  autoriser ses comptes sur l'application de quelqu'un d'autre : `NOT_PROVEN`. Une application par personne évite la
  question et garde sa clé privée à chacune.

## Prérequis

1. La personne s'est connectée une fois à `https://budget.smadja.dev` avec Authentik et a créé son foyer.
2. Elle voit « Bank sync » dans les réglages de Sure (réservé aux administrateurs du foyer). Sinon, ne pas continuer :
   lui dire de demander à Paul.
3. Elle a un compte BoursoBank actif, avec l'application mobile installée (pour valider l'accès).
4. Elle n'invite personne dans son foyer Sure tant que Paul n'a pas dit que Sure est mis à jour (voir « Limites »).

## Étapes

Les noms d'écran d'Enable Banking (« Control Panel », « Activate by linking accounts », mode par certificat) viennent de leur documentation, pas d'une session réelle : `NOT_PROVEN`. Si l'écran diffère, la personne décrit ce qu'elle voit et l'agent n'invente pas de libellé. L'adresse de retour de Sure suit le même principe.

1. La personne ouvre Sure, « Settings > Bank sync > Enable Banking » et lit l'adresse de retour affichée. En
   production elle ressemble à `https://budget.smadja.dev/enable_banking_items/callback`. L'agent compare avec
   l'adresse lue dans Sure ; seule l'adresse affichée par Sure fait foi.
2. Elle crée un compte sur [enablebanking.com](https://enablebanking.com), puis dans le Control Panel une application
   de **production**. Elle choisit le mode d'authentification par certificat et enregistre l'adresse de retour de
   l'étape 1, à l'identique (sinon : `REDIRECT_URI_NOT_ALLOWED`).
3. Enable Banking fabrique la clé privée et le certificat dans le navigateur de la personne. Elle les enregistre dans
   son gestionnaire de mots de passe, pas dans un dossier synchronisé ni dans un message.
4. Elle clique « Activate by linking accounts » dans le Control Panel, choisit la France puis « Boursorama Banque » (le nom de BoursoBank chez Enable Banking), se connecte
   **elle-même** sur la page de la banque et valide dans l'application BoursoBank. L'application passe de « Inactive »
   à « Active ».
5. Dans Sure, elle colle l'identifiant d'application (non secret) dans son champ et, dans « Client Certificate », la pièce que ce champ demande à l'écran (certificat et, si Sure l'exige, clé privée, tels que fournis par Enable Banking). L'agent ne devine pas : il lui fait lire l'intitulé du champ. Puis elle enregistre.
6. Elle choisit le pays « France » et la banque « BoursoBank », puis termine l'autorisation sur la page de la banque.
7. Elle attend la première synchronisation, puis ouvre « Comptes ».

## Preuve de réussite

La connexion apparaît dans « Bank sync » sans bouton « Reconnect », et ses comptes s'affichent dans Sure avec des
transactions récentes. La personne le confirme à l'agent ; l'agent ne lit pas ses montants pour le vérifier.

## En cas d'échec

| Signe | Cause probable | Geste de la personne |
|---|---|---|
| `REDIRECT_URI_NOT_ALLOWED` | adresse enregistrée différente de celle de Sure | corriger l'adresse dans Enable Banking |
| « Boursorama Banque » absente de la liste | banque non offerte à cette application | arrêter, prévenir Paul par le canal habituel de la personne : repli par import CSV (« Importer ») |
| Liaison réussie mais aucune donnée, ou devise « XXX » | la banque annonce la devise « XXX » au niveau du compte ([signalement](https://github.com/dtymoszenko/FlyBudget/issues/237), autre outil, non confirmé) | prévenir Paul ; repli CSV |
| Plusieurs comptes pour un seul compte courant (comptes « carte » en plus) | Boursorama expose les compartiments de carte comme comptes séparés ([signalement](https://github.com/Cloeille/picsou-finance/issues/664)) | normal : la personne masque ou désactive les doublons dans Sure |
| La banque demande une validation sur un autre appareil et échoue | authentification découplée, non gérée par Sure | idem, repli CSV |
| Synchronisation vide ou en erreur après la liaison | Sure ne joint pas Enable Banking : sortie réseau `NOT_TESTED` | prévenir Paul, avec l'heure |
| « Reconnect » | consentement expiré ou fermé par la banque | cliquer « Reconnect » et revalider dans l'application de la banque |

## Renouvellement

Le consentement dure au plus 90 jours dans la version installée de Sure (0.7.5-hotfix.3). Le plafond de 180 jours
dépend d'une modification amont qui n'est pas dans cette version ([PR 3038](https://github.com/we-promise/sure/pull/3038)).
L'agent rappelle la date à la personne et lui demande de cliquer « Reconnect » à l'échéance. Aucun jeton de la banque ne
passe par l'agent.

## Arrêter et révoquer

La personne supprime la connexion dans Sure, retire l'accès dans son application BoursoBank (autorisations des
tiers) et supprime l'application dans Enable Banking. Les comptes déjà importés restent dans son foyer Sure ; elle les
supprime elle-même si elle le veut.

## Limites connues

- Sure 0.7.5-hotfix.3 renvoie la clé privée aux autres membres d'un même foyer après chaque synchronisation (bug
  [4043](https://github.com/we-promise/sure/issues/4043), corrigé dans 0.7.6-alpha.5). Tant que Sure n'est pas mis à
  jour, un foyer Sure reste à une seule personne.
- Le serveur MCP de Sure (`paul-agent`, lecture seule) lit le foyer de Paul seulement. Un agent de proche ne lit pas
  ses comptes bancaires : il guide, la personne regarde elle-même.
- Conditions d'utilisation d'Enable Banking (« Restriction of Use ») non lues en entier : l'usage individuel et non
  commercial est dit par la page de documentation citée plus haut ; le reste est `NOT_PROVEN`.
