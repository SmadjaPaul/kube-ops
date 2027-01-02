# Essai OpenCode Go derrière Agentgateway (PLT-1208)

Alias `code/essai-opencode` → DeepSeek V4.1 Flash d'OpenCode Go. Une seule clé, `essai-opencode`, avec un budget
bloquant de 20 000 000 jetons par 24 h. Aucun alias, défaut ou consommateur existant ne change.

Aucun usage par un proche avant la décision fusionnée (fournisseur nouveau, données personnelles).

## Gestes de Paul avant tout appel

1. Souscrire Go, créer une clé réservée à la passerelle, laisser « Use balance » désactivé.
2. Doppler (`cluster/prd`) : poser `APP_AGENTGATEWAY_OPENCODE_GO_API_KEY` (clé OpenCode) et
   `APP_AGENTGATEWAY_OPENCODE_ESSAI_CLIENT_KEY` (valeur aléatoire longue, celle que le client d'essai envoie).
3. Redémarrer la passerelle après la première synchronisation : les variables sont lues au démarrage.

Sans ces deux clés, la passerelle démarre ; l'alias n'est appelable par personne.

## À mesurer

- Jetons d'entrée, de sortie et en cache (tableau Grafana « Agentgateway »).
- Part du quota : `GET https://opencode.ai/inference/go/v1/usage`. Le quota Go est **partagé** entre les modèles et a
  trois fenêtres (5 h, semaine, mois).
- Appels d'outils sur plusieurs tours, flux, erreurs 429.

## Non prouvé

Aucun appel réel au fournisseur : valeur de l'en-tête `x-opencode-session`, identifiant du modèle, comptage.

## Retour arrière

Revert de la PR, puis suppression des deux clés Doppler et résiliation dans la console OpenCode.
