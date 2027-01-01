# Vie courante : échéances et abonnements dans l'assistant (PRD-243 à PRD-246)

Rakazo n'exécute pas de code. Ces deux calculs lui arrivent donc comme outils de la passerelle, sur des connexions déjà faites : aucun geste de plus.

| Outil | Adresse | Lit | Écrit |
| --- | --- | --- | --- |
| `analyser_abonnements` | `/budget/mcp` | les dépenses de la personne dans Sure, 25 mois par défaut | rien |
| `calculer_echeances` | `/taches/mcp` | la seule fiche donnée par l'assistant (santé, voiture ou objet) | rien |

- **Service** `vie-courante-mcp` (espace `mcp-gateway`), bibliothèque standard, aucun secret, aucun journal, joignable par la passerelle seule. Sa sortie réseau est la Gateway interne et l'intercepteur KEDA ; le code n'y appelle que Sure et refuse les redirections.
- **Clé Sure** : celle que la passerelle calcule déjà pour la personne. La clé permet d'écrire dans Sure ; le service ne sait faire que `GET /api/v1/transactions`.
- **Vie privée** : le calcul rend un résultat, pas la liste des opérations. Seules celles à vérifier y figurent (double prélèvement, ligne à confirmer). `listTransactions` reste offert à part. Une date de naissance donnée pour la santé traverse le service sans être gardée.
- **Panne** : `failureMode: failOpen`. Service arrêté : Sure et Vikunja continuent. Service bloqué (connexion acceptée, aucune réponse) : la liste des outils peut dépasser les 20 s de Rakazo, jusqu'au redémarrage par la sonde.
- **Limites** : plus de 60 pages de dépenses (6 000 opérations) donne un refus, jamais un résultat partiel. Au-delà de 15 s de lecture, un refus demande moins de mois. Un prélèvement « tous les 30 jours » dérive dans le mois : l'historique se coupe en deux lignes, le total par an reste juste. Un marchand à plus de 600 achats n'est pas analysé : il est nommé dans `non_analyses`. Un abonnement annuel chez un marchand où la personne achète aussi autre chose devient une question (`a_confirmer`), hors du total ; un paiement toutes les deux semaines aussi. Si son prix a changé entre les deux paiements, il n'est pas signalé.
- **Source du calcul** : `abonnements.py` et `echeances.py` sont une copie du plugin `vie-courante` d'agent-harness. Un correctif se fait ici d'abord ; le plugin prendra l'outil de la passerelle après l'essai réel.

## Rappel quotidien (à créer dans Rakazo par la personne)

Routine à 8 h, avec la connexion Tâches :

> Dans mon projet « Échéances », lis les tâches ouvertes dues dans les 7 jours et celles dont un rappel tombe aujourd'hui. S'il n'y en a pas, n'envoie rien. Sinon, une ligne par tâche : quoi, pour quand, le prochain geste.

## Contrôles

- `bash tests/harness/vie-courante-mcp-test.sh` : calculs, clé, pages et refus, contre un Sure fictif.
- `bash tests/harness/mcp-gateway-contract-test.sh` : les deux cibles, leur clé et leurs en-têtes, mot pour mot.

Retour arrière : annuler la PR. Aucune donnée n'est gardée par ce service.
