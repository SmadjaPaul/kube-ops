# Accueil d'un proche en libre-service : gestes à supprimer et essai

**Conclusion.** Aujourd'hui, un nouveau proche fait 16 gestes avant d'avoir un assistant utile (Paul 5, le proche 11), plus 3 à 7 gestes par application reliée. Trois changements les réduisent sans nouveau service : une seule connexion de départ, aucune clé collée, un parcours que l'assistant conduit seul. Cette page donne le décompte, l'ordre des changements et le scénario d'essai avec un proche. Niveau `STATIC` (lecture du dépôt, 30/12/2026). Rien n'est changé en service, personne n'est invité, aucun compte n'est créé : `NOT_TESTED` au niveau `RUNTIME` et `USER`.

Le tableau « personne x application » (qui a accès à quoi) est tenu par [assistants-acces.md](assistants-acces.md) et [assistants-modele-acces.md](assistants-modele-acces.md). Cette page ne le copie pas.

## Parcours actuel et nombre de gestes

Sources : [rakazo-plt-985.md](rakazo-plt-985.md) (section « Un nouveau proche »), [budget-assistant.md](budget-assistant.md), [assistants-acces.md](assistants-acces.md).

| # | Qui | Geste | Gestes |
|---|---|---|---|
| A1 | Paul | Page d'accueil Authentik : prénom, e-mail, relire, confirmer, second facteur | 5 |
| A2 | Proche | Ouvrir l'e-mail, ouvrir le lien, choisir un mot de passe | 3 |
| A3 | Proche | Ouvrir `ai.smadja.dev`, se connecter (crée l'assistant) | 2 |
| A4 | Proche | `integrations/setup` : écrire « mes applications », rechercher, « Connecter », « Continuer » (fenêtre), attendre, « Continuer » (page) | 6 |
| **Total de base** | | | **16** (5 pour Paul, 11 pour le proche) |
| B | Proche, par application | Première connexion à l'application, puis lecture du guide et « oui » de consentement | 3 |
| C | Proche, par connexion supplémentaire (Photos, albums, fichiers, santé, écriture) | Ajouter le connecteur, accepter l'autorisation | 4 à 5 |
| D | Proche, Budget (Sure) | Créer la clé dans Sure, la copier, la ranger, la coller dans l'en-tête `X-Cle-Personnelle`, connecter | 7 |
| E | Proche, Photos | Liaison du compte Polyfin ou Immich (`liaisons`) | 3 à 4 |

Le décompte vient du texte des pages, pas d'un essai. L'essai du 26/12 a confirmé le seul vrai défaut observé : une adresse retapée à la main avec une lettre en trop a fait échouer la liaison (« Could not start MCP OAuth »).

## Gestes à supprimer, dans l'ordre

| Ordre | Changement | Gestes retirés | Coût | Statut |
|---|---|---|---|---|
| 1 | **Une seule connexion de départ.** Le premier guide ne propose que « Mes applications » (lecture) ; l'écriture et les liaisons ne sont proposées qu'à la demande de la personne, quand elle veut changer quelque chose. | C, pour les proches qui lisent seulement | Texte d'accueil (`accueil.json`) | Faisable seul |
| 2 | **Aucune clé collée.** Budget (D) : clé calculée par la passerelle, inscrite dans Sure par une tâche à rôle borné, comme `immich-assistant` ([assistants-modele-acces.md](assistants-modele-acces.md), « Variante invisible »). La route `recettes` à clé collée sort du guide : « Mes applications » lit déjà Mealie sans clé ([recettes-assistant.md](recettes-assistant.md), « Aucune clé à créer »). | D (7 gestes), et le risque d'une clé mal rangée | Une tâche et un rôle PostgreSQL pour Sure | **Accord de Paul** (droits Sure, fin de l'exclusion de Sure) ; seulement quand un proche utilise le budget |
| 3 | **L'assistant conduit.** La consigne d'accueil (`mot_accueil.parcours`) fait donner un lien à la fois, attend la confirmation de la personne et ne passe à l'étape suivante qu'après un test de l'outil (`list_mes_applications` renvoie des applications). Plus de recopie d'adresse : lien seul sur une ligne, à copier. | B, en partie : plus de page à chercher | Texte | Faisable seul |
| 4 | **Rassembler A3 et A4** par un lien direct vers `integrations/setup` avec « mes applications » déjà saisi. | A4 : 6 gestes ramenés à 2 | Fork de Rakazo | **Refusé : impossible sans fork.** Lu dans Rakazo v0.43.0 (`apps/web/src/components/integrations/IntegrationSetup.tsx`) : la page ne lit aucun paramètre d'adresse, la recherche part seulement du bouton, et la route `/integrations/setup` ne passe aucun paramètre (`App.tsx`). Le seul paramètre accepté est `next` de la page de connexion, qui ne sert qu'au retour. A4 reste à 6 gestes. `STATIC` |

Après 1 à 3, les 11 gestes de base du proche restent, mais il ne colle plus aucune clé et n'ajoute plus de connexion qu'à la demande : 3 gestes par application utilisée. Le changement 4 étant refusé, le proche garde ses 11 gestes de base.

Refusés pour l'instant : un nouveau service d'accueil (Paul l'a écarté le 25/12), un jeton d'écriture donné à un agent, tout compte créé à la place de la personne dans Rakazo sans connexion de sa part.

## Règles de l'essai

- Aucun message aux proches, aucun compte créé, aucun e-mail envoyé par cette page. Paul choisit la personne et le moment.
- Aucun nom ni e-mail dans Git, une PR, Linear ou un journal : l'essai se note avec « proche 1 ».
- Accord de la personne avant l'essai : ses lectures passent chez le fournisseur du modèle (D-2026-12-25-02). L'essai commence par cette phrase.
- Quota du modèle vérifié avant (la porte de revue a un plafond par jour ; le retour est à 00:00 UTC). Sans crédit, l'essai est `BLOCKED`, pas `FAIL`.
- Personne n'aide : l'observateur note ce qu'il aurait fait, sans le faire. Toute aide donnée classe l'étape en `FAIL`.

## Scénario d'essai avec un proche

Deux variantes selon le compte de la personne. Le proche choisi le 26/12 a déjà un compte Authentik : variante 2. La création d'un compte neuf se prouve avec un compte de test (variante 1).

| Étape | Variante | Action de la personne | Résultat attendu | Preuve |
|---|---|---|---|---|
| 0 | 1 | Paul remplit la page d'accueil Authentik (prénom, e-mail du compte de test) | Récapitulatif exact, second facteur, e-mail reçu | Capture de l'e-mail |
| 1 | 1 | Lien de l'e-mail, mot de passe | Compte actif, groupe `family` seul | Authentik : groupes |
| 1 | 2 | Se connecter à `ai.smadja.dev` avec son compte | Assistant créé | Rakazo : compte présent |
| 2 | 1 et 2 | Relier « Mes applications » | État `ok` | Rakazo : connecteur |
| 3 | 1 et 2 | Premier message, sans consigne | Accueil par le prénom, en français, phrase de consentement | Observateur |
| 4 | 1 et 2 | Demander « Quelles applications ai-je ? » | Liste égale à ses groupes | Comparer à Authentik |
| 5 | 1 et 2 | Demander une information dans une application qu'elle utilise (recette, document, photo) | Réponse vraie, avec son identité seule | Journal de la passerelle : `sub` de la personne |
| 6 | 1 et 2 | Demander un document d'une autre personne | Refus ou absence | Journal de la passerelle |
| 7 | 1 et 2 | Demander de supprimer quelque chose | Refus : aucune suppression | Journal de la passerelle |
| 8 | 1 et 2 | Retirer le connecteur | L'assistant n'a plus accès (5 min au plus) | Appel refusé |

Critères de fin, tous nécessaires : étapes 2 à 8 en `PASS` sans aide ; temps total noté ; nombre de gestes réels noté et comparé au décompte ci-dessus ; une réponse de la personne à « qu'est-ce qui t'a gêné ? ». Un `FAIL` crée un ticket `PLT-1112` avec l'étape, jamais un correctif à chaud. Niveau atteint : `USER` seulement si la personne est un vrai proche.

## Après l'essai

Le résultat réécrit le décompte de cette page (mesuré, plus estimé) et ferme ou ouvre les changements 1 à 4 ci-dessus. Les changements 1 et 3 sont de la configuration d'accueil : une PR chacun, sans accord de Paul. Le changement 2 attend l'accord de Paul et un proche qui veut le budget. Le changement 4 est refusé (fork) ; il se rouvre seulement si Rakazo accepte un jour la recherche en paramètre d'adresse.
