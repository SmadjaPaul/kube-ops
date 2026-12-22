# mcp-gateway : route `claude-cloud` (portail MCP Cloudflare)

## Conclusion

La route `/claude-cloud/mcp` donne une lecture du homelab aux sessions cloud de Claude, par un portail
Cloudflare Access. Elle est ouverte depuis le 22/12/2026 (empreinte réelle de la clé du portail).
Décision et mandat : D-2026-12-21-03 (journal homelab-infra). Ordre d'activation et preuves : runbook
`docs/operations/mcp-portal-claude-cloud-runbook.md` de homelab-infra. Niveau atteint : RUNTIME
pour le chemin réseau (Gateway, tunnel, Service) ; la liste d'outils par le portail est `NOT_TESTED`.

## Contrat

| Sujet | Valeur |
|---|---|
| Authentification | clé statique du portail, `keyHash` SHA-256 seul dans Git, mode `strict` ; l'identité de Paul est vérifiée avant, par Access |
| Outils | Argo CD (2), Optio (3), RHDH (5), lecture seulement ; `list_applications` exige `limit` de 1 à 10 |
| Réseau | entrée depuis les pods `cloudflared` du homelab, port 3000 ; aucun hostname public ; Service port 80 vers le même port |
| Identifiants amont | ceux en lecture déjà montés pour la route `engineering`, et le jeton RHDH |
| Listes vides | `prompts/list`, `resources/list` et `resources/templates/list` répondent une liste vide (voir ci-dessous) |

agentgateway 1.8.1 annonce toujours `prompts` et `resources`, même si aucun amont n'en a. La synchronisation du
portail échouait avec 0 outil (relevé le 22/12/2026). Déduction, non observée dans une trace du portail : il demande
`prompts/list` parce que `prompts` est annoncé, et la passerelle lui relaie l'erreur `-32601` d'un amont.
`failureMode: failOpen` ne suffit pas : si tous les amonts refusent, l'erreur
reste. Une transformation de la seule route `claude-cloud` remplace cette erreur par une liste vide.

GitHub et Linear sont absents : une session cloud a déjà ses propres accès.

## Ouvrir ou changer la clé

Une PR remplace les 64 zéros de `keyHash` par l'empreinte lue dans Doppler
(`MCP_PORTAL_CLAUDE_CLOUD_KEY_SHA256`). L'empreinte n'est pas une clé.

## Fermer

Remettre les 64 zéros. L'effet arrive à la réconciliation Argo CD ; vérifier que la passerelle a rechargé sa
configuration (un appel avec l'ancienne clé doit répondre `401`).

`NOT_TESTED` : refus réel de l'empreinte nulle, liste d'outils depuis une session cloud.
