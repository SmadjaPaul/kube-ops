# Vie courante : échéances dans l'assistant (PRD-243 à PRD-245)

Rakazo n'exécute pas de code. Ce calcul lui arrive donc comme outil de la passerelle, sur la connexion Tâches déjà faite : aucun geste de plus. L'analyse des abonnements (PRD-246) suit dans une PR à part.

| Outil | Adresse | Lit | Écrit |
| --- | --- | --- | --- |
| `calculer_echeances` | `/taches/mcp` | la seule fiche donnée par l'assistant (santé, voiture ou objet) | rien |

- **Service** `vie-courante-mcp` (espace `mcp-gateway`), bibliothèque standard, aucun secret, aucun journal, aucune sortie réseau, joignable par la passerelle seule.
- **Vie privée** : une date de naissance donnée pour la santé traverse le service sans être gardée.
- **Panne** : `failureMode: failOpen`. Service arrêté : Vikunja continue. Service bloqué (connexion acceptée, aucune réponse) : la liste des outils peut dépasser les 20 s de Rakazo, jusqu'au redémarrage par la sonde.
- **Source du calcul** : `echeances.py` est une copie du plugin `vie-courante` d'agent-harness. Un correctif se fait ici d'abord ; le plugin prendra l'outil de la passerelle après l'essai réel.

## Rappel quotidien (à créer dans Rakazo par la personne)

Routine à 8 h, avec la connexion Tâches :

> Dans mon projet « Échéances », lis les tâches ouvertes dues dans les 7 jours et celles dont un rappel tombe aujourd'hui. S'il n'y en a pas, n'envoie rien. Sinon, une ligne par tâche : quoi, pour quand, le prochain geste.

## Contrôles

- `bash tests/harness/vie-courante-mcp-test.sh` : calculs et refus.
- `bash tests/harness/mcp-gateway-contract-test.sh` : la cible et ses en-têtes, mot pour mot.

Retour arrière : annuler la PR. Aucune donnée n'est gardée par ce service.
