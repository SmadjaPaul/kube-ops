# Essai : une question à choix dans la conversation (PLT-1190)

**Conclusion.** Un serveur MCP peut poser une question à choix et recevoir la réponse, sans texte à taper. Prouvé en local avec
agentgateway 1.8.1 et le client MCP de Rakazo v0.43.0 (`STATIC`), puis validé par Paul dans Rakazo le 31/12/2026 (`USER`).
Dans Claude Code : `NOT_TESTED`.

## Ce qui est déployé

- Serveur `mcp-gateway/essai-cartes` : un outil, `proposer_creneau`, trois créneaux inventés. Il n'écrit rien et n'a aucune sortie réseau.
- Route `/essai-cartes/mcp`, client Authentik `mcp-essai-cartes`, ouvert à Paul seul.
- La question suit la version MCP `2026-07-28` : réponse `input_required`, puis second appel avec le choix. L'état est signé et expire en 30 min.
- Application sans cette fonction : le même outil rend la liste en texte.
- Écart accepté pour l'essai : le serveur ne contrôle pas les en-têtes `MCP-Protocol-Version`, `Mcp-Method` et `Mcp-Name`. Seule la passerelle le joint.

## Ce que l'essai a montré

| Cas (passerelle réelle, en local) | Résultat |
|---|---|
| Route à une seule cible : choix, « Aucun ne convient », refus | PASS |
| Route à plusieurs cibles, dont une plus ancienne | question absente, repli en texte |

Conséquence : un service qui pose des questions a besoin de sa propre route. `/paul-agent/mcp` ne convient pas aujourd'hui.

## Ordre de fusion

Le client Authentik d'abord (kube-ops#3493). Quand `https://auth.smadja.dev/application/o/mcp-essai-cartes/jwks/` répond 200, la route.
Raison : [Ordre et démarrage](mcp-ajouter.md#ordre-et-démarrage-plt-1160).

## Essai à faire

1. Dans Rakazo, ajouter la connexion `https://mcp.smadja.dev/essai-cartes/mcp` et se connecter avec Authentik.
2. Demander : « Propose-moi un créneau d'essai ». Attendu : quatre choix à cliquer, puis une phrase qui reprend le choix.
3. Refuser une fois. Attendu : l'agent ne repose pas la question.

Dans Claude Code (v2.1.323 ou plus, terminal du Mac, réseau local ou NetBird), avec le même client Authentik :

```sh
claude mcp add --transport http --client-id mcp-essai-cartes --callback-port 8461 essai-cartes https://mcp.smadja.dev/essai-cartes/mcp
```

Puis `/mcp` pour se connecter, et la même demande. claude.ai et l'application mobile ne joignent pas la passerelle : elle reste interne.

La carte dessinée par le serveur (MCP Apps) attend Rakazo v0.50.0 (PLT-1191).

## Retrait

1. PR 1 : annuler le commit de la route. Il porte la route, le serveur, le réseau, le volume, `kustomization.yaml`, les tests et leurs listes.
2. Vérifier que la passerelle est prête et que le pod `essai-cartes-mcp` a disparu.
3. PR 2 : passer l'application et le provider à `state: absent`, retirer les deux lignes d'inventaire.
4. Supprimer le Secret `essai-cartes-mcp-bearer` du namespace `mcp-gateway` : `creationPolicy: Orphan` le garde.
