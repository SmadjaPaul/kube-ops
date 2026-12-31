# Essai : une question à choix dans la conversation (PLT-1190)

**Conclusion.** Un serveur MCP peut poser une question à choix et recevoir la réponse, sans texte à taper. Prouvé en local avec
agentgateway 1.8.1 et le client MCP de Rakazo v0.43.0 (`STATIC`). Dans l'interface de Rakazo et dans Claude : `NOT_TESTED`.

## Ce qui est déployé

- Serveur `mcp-gateway/essai-cartes` : un outil, `proposer_creneau`, trois créneaux inventés. Il n'écrit rien et n'a aucune sortie réseau.
- Route `/essai-cartes/mcp`, client Authentik `mcp-essai-cartes`, ouvert à Paul seul.
- La question suit la version MCP `2026-07-28` : réponse `input_required`, puis second appel avec le choix. L'état est signé et expire en 30 min.
- Application sans cette fonction : le même outil rend la liste en texte.

## Ce que l'essai a montré

| Cas (passerelle réelle, en local) | Résultat |
|---|---|
| Route à une seule cible : choix, « Aucun ne convient », refus | PASS |
| Route à plusieurs cibles, dont une plus ancienne | question absente, repli en texte |

Conséquence : un service qui pose des questions a besoin de sa propre route. `/paul-agent/mcp` ne convient pas aujourd'hui.

## Essai à faire

1. Dans Rakazo, ajouter la connexion `https://mcp.smadja.dev/essai-cartes/mcp` et se connecter avec Authentik.
2. Demander : « Propose-moi un créneau d'essai ». Attendu : quatre choix à cliquer, puis une phrase qui reprend le choix.
3. Refuser une fois. Attendu : l'agent ne repose pas la question.

La carte dessinée par le serveur (MCP Apps) attend Rakazo v0.50.0 (PLT-1191).

## Retrait

Retirer la route, `essai-cartes-mcp.yaml`, le script, la règle réseau et le volume, puis passer les objets Authentik à `state: absent`.
