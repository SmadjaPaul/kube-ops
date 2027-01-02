# Essai OpenCode Go derrière Agentgateway (PLT-1208)

Alias `code/essai-opencode` → DeepSeek V4.1 Flash d'OpenCode Go. Une seule clé, `essai-opencode`, avec un budget
bloquant de 20 000 000 jetons par 24 h.

## Secours de la famille

`personal/famille` répond par DeepSeek-Flash de MiniMax. Sur un quota MiniMax épuisé (429 ou 402), la passerelle
passe à **DeepSeek V4.1 Flash** d'OpenCode Go pendant 5 minutes, puis réessaie MiniMax. La demande refusée est rejouée jusqu'à
64 Kio ; au-delà, la suivante est servie. La génération d'images ne bascule pas (`images/rakazo` reste chez MiniMax) ; une image jointe à la
conversation part à DeepSeek (`NOT_TESTED`).
Les données des proches partent alors chez OpenCode, et son fournisseur peut être hors UE et États-Unis : décision homelab-infra fusionnée avant tout merge.

Le quota Go est partagé entre l'essai et le secours.

## Gestes de Paul avant tout appel

1. Souscrire Go, créer une clé réservée à la passerelle, laisser « Use balance » désactivé.
2. Console OpenCode, Settings > Privacy : région « Global » pour DeepSeek V4.1 Flash (exigée par Go).
3. Doppler (`cluster/prd`) : poser `APP_AGENTGATEWAY_OPENCODE_GO_API_KEY` (clé OpenCode) et
   `APP_AGENTGATEWAY_OPENCODE_ESSAI_CLIENT_KEY` (valeur aléatoire longue, celle que le client d'essai envoie).
4. Redémarrer la passerelle après la première synchronisation : les variables sont lues au démarrage.

Sans ces deux clés, la passerelle démarre ; l'alias d'essai n'est appelable par personne et le secours de la famille échoue (401).

## À mesurer

- Jetons d'entrée, de sortie et en cache (tableau Grafana « Agentgateway »).
- Part du quota : `GET https://opencode.ai/inference/go/v1/usage`. Le quota Go est **partagé** entre les modèles et a
  trois fenêtres (5 h, semaine, mois).
- Appels d'outils sur plusieurs tours, flux, erreurs 429.
- Secours : une conversation avec outils, une image jointe et une longue conversation chez DeepSeek.

## Non prouvé

Aucun appel réel au fournisseur : valeur de l'en-tête `x-opencode-session`, identifiant du modèle, comptage.

## Retour arrière

Revert de la PR, puis suppression des deux clés Doppler et résiliation dans la console OpenCode.
