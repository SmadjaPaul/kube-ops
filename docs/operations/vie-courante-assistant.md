# Vie courante : échéances, abonnements et gain dans l'assistant (PRD-243 à PRD-246, PLT-1197, PRD-164)

Rakazo n'exécute pas de code. Ces trois calculs lui arrivent donc comme outils de la passerelle, sur des connexions déjà faites : aucun geste de plus.

| Outil | Adresse | Lit | Écrit |
| --- | --- | --- | --- |
| `analyser_abonnements` | `/budget/mcp` | les dépenses de la personne dans Sure, 25 mois par défaut | rien |
| `comparer_options` | `/budget/mcp` | les seules options données par l'assistant (prix, frais, minutes, km) | rien |
| `calculer_echeances` | `/taches/mcp` | la seule fiche donnée par l'assistant (santé, voiture, objet ou micro-entreprise) | rien |

- **Service** `vie-courante-mcp` (espace `mcp-gateway`), bibliothèque standard, aucun secret, aucun journal, joignable par la passerelle seule. Sa sortie réseau est la Gateway interne et l'intercepteur KEDA ; le code n'y appelle que Sure et refuse les redirections.
- **Clé Sure** : celle que la passerelle calcule déjà pour la personne. La clé permet d'écrire dans Sure ; le service ne sait faire que `GET /api/v1/transactions`.
- **Vie privée** : le calcul rend un résultat, pas la liste des opérations. Seules celles à vérifier y figurent (double prélèvement, ligne à confirmer). `listTransactions` reste offert à part. Une date de naissance donnée pour la santé traverse le service sans être gardée.
- **Panne** : `failureMode: failOpen`. Service arrêté : Sure et Vikunja continuent. Service bloqué (connexion acceptée, aucune réponse) : la liste des outils peut dépasser les 20 s de Rakazo, jusqu'au redémarrage par la sonde.
- **Limites** : plus de 60 pages de dépenses (6 000 opérations) donne un refus, jamais un résultat partiel. Au-delà de 15 s de lecture, un refus demande moins de mois. Un prélèvement « tous les 30 jours » dérive dans le mois : l'historique se coupe en deux lignes, le total par an reste juste. Un marchand à plus de 600 achats n'est pas analysé : il est nommé dans `non_analyses`. Un abonnement annuel chez un marchand où la personne achète aussi autre chose devient une question (`a_confirmer`), hors du total ; un paiement toutes les deux semaines aussi. Si son prix a changé entre les deux paiements, il n'est pas signalé.
- **Source du calcul** : `abonnements.py` et `echeances.py` sont une copie du plugin `vie-courante` d'agent-harness. Un correctif se fait ici d'abord ; le plugin prendra l'outil de la passerelle après l'essai réel.

## Est-ce que ça vaut le coup ? (PLT-1197)

`coût = prix + frais + km × coût au km + minutes / 60 × valeur de l'heure` (20 € par défaut, réglable à chaque appel).

- Une donnée absente (prix, frais, minutes, km, ou coût au km quand il y a un trajet) sort l'option en `inconnues`. Elle ne vaut jamais zéro.
- À coût égal, on ne bouge pas : contrat actuel, puis livraison, drive, changement, rayons. Les rayons ne passent devant le drive que si leur économie dépasse le temps en plus.
- L'appelant calcule les frais de livraison pour le panier de chaque option (seuils), y compris ce qui reste à livrer après un trajet.
- `gain.py` n'existe qu'ici. Aucune copie dans agent-harness.

## Rappel quotidien (à créer dans Rakazo par la personne)

Routine à 8 h, avec la connexion Tâches :

> Dans mon projet « Échéances », lis les tâches ouvertes dues dans les 7 jours et celles dont un rappel tombe aujourd'hui. S'il n'y en a pas, n'envoie rien. Sinon, une ligne par tâche : quoi, pour quand, le prochain geste.

## Micro-entreprise (PRD-164)

Le genre `freelance` pose douze mois d'échéances : TVA, Urssaf, CFE, déclaration de revenus, facturation électronique, CRA et facture. Rien n'est déclaré, émis ni envoyé. À demander à l'assistant, une fois, puis à refaire chaque trimestre :

> Pose mes échéances de micro-entreprise dans mon projet « Échéances ».

## Contrôles

- `bash tests/harness/vie-courante-mcp-test.sh` : calculs, clé, pages et refus, contre un Sure fictif.
- `bash tests/harness/mcp-gateway-contract-test.sh` : les trois cibles, leur clé et leurs en-têtes, mot pour mot.

Retour arrière : annuler la PR. Aucune donnée n'est gardée par ce service.
