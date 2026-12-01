# Optio : travail privé par Agentgateway (PLT-515)

Diagnostic et retour arrière. Exploitation générale : [optio.md](optio.md).
Ne jamais écrire, afficher ni committer une valeur de secret (clé, jeton, en-tête).

## Fonctionnement

- Travail dont le propriétaire est « moi » (travail privé de l'utilisateur Optio configuré,
  `OPTIO_GATEWAY_USER_ID` dans `k8s/applications/platform/optio/secret-sync.yaml`) : connexion par
  l'Agentgateway du cluster (`http://agentgateway.agentgateway.svc.cluster.local:4000`).
- Le CronJob `optio-secret-sync` (toutes les 15 min) écrit trois lignes privées (portée `user`)
  dans le magasin chiffré d'Optio :
  - `OPTIO_GATEWAY_URL` : URL de la passerelle ;
  - `OPTIO_GATEWAY_KEY` : clé virtuelle `optio` de la passerelle (Secret `optio-llm`) ;
  - `CLAUDE_AUTH_MODE` = `gateway` (écrite en dernier).
- Une connexion Optio privée exporte l'URL et la clé dans le pod d'agent.
- Travail dont le propriétaire est l'organisation : connexion de l'instance, inchangée.
- Alias de modèle de la passerelle (`k8s/applications/platform/agentgateway/resources.yaml`) :
  `text/strong` et `code/frontier`, choisis à chaque exécution, avec la fenêtre de contexte 200k.

**Comportement non documenté par Optio amont : à revérifier à chaque mise à jour d'Optio.**

## Tâches Pi : clé `optio-pi` (PLT-542)

- Clé virtuelle `optio-pi` (`k8s/applications/platform/agentgateway/optio-pi-key.yaml`), générée dans le
  cluster. Alias admis : `text/strong` seul. Budget : 60 000 000 tokens par 24 h, blocage au dépassement.
  `code/frontier` est refusé : un ticket `agent:opus` reste sur Claude Code.
- `optio-secret-sync` l'écrit dans la ligne privée `OPENAI_API_KEY` (le nom que le sélecteur de
  credential Pi d'Optio 0.26.4 accepte). Le journal du Job donne `credential=secret:<uuid>` : cet
  identifiant n'est pas un secret. C'est la valeur de `metadata.agentOptions.credential`, et son UUID est
  `OPTIO_PI_CREDENTIAL_ID` pour le dispatcher.
- Toute tâche Pi doit envoyer ce `credential`. Sans lui, Optio donne à Pi toutes les clés de fournisseur
  qu'il trouve.
- Ne pas lancer de tâche Codex ou OpenCode pour cet utilisateur : elle prendrait la même ligne
  `OPENAI_API_KEY` et l'enverrait à un hôte public.
- La connexion privée de la passerelle s'applique à tous les agents si son affectation n'a pas de filtre :
  la clé `optio` est alors aussi dans l'environnement du run Pi. Le lanceur Pi ne la transmet pas au
  harnais. **NON VÉRIFIÉ** : le filtre actuel de l'affectation.
- Retour arrière : revert du commit, puis suppression de la ligne privée `OPENAI_API_KEY` dans Optio
  (le revert seul la laisse en place).

## Tâches `agent:opus` : clé `optio-frontier` (PLT-607)

- La clé virtuelle `optio-frontier` (`k8s/applications/platform/agentgateway/optio-frontier-key.yaml`) est
  générée dans le cluster. C'est la seule clé qui atteint l'API Claude payante (`code/frontier`). Elle
  admet aussi `text/strong`. Budgets : 0,80 USD / 24 h, 1,10 USD / 7 j et 50 000 000 tokens / 24 h, `Block`. Un dépassement ne
  bloque que les tâches qui s'authentifient avec cette clé. La clé `optio` n'admet plus que `text/strong`.
- `optio-secret-sync` l'écrit dans la ligne privée `ANTHROPIC_API_KEY` et journalise
  `credential=secret:<uuid>`. Cet UUID devient `OPTIO_FRONTIER_CREDENTIAL_ID` dans la commande du
  travail planifié. Le dispatcher l'envoie dans `agentOptions.credential` des seules tâches `code/frontier`.
  Sans cet UUID, les tickets `agent:opus` attendent : ils ne sont pas créés.
- Portée de la ligne (source Optio v0.26.4). `CLAUDE_AUTH_MODE` = `gateway` la tient hors des tâches
  **claude-code uniquement** (`pooled-agent-env.ts` : `ANTHROPIC_API_KEY` seulement en mode `api-key`). Une
  tâche **Pi sans credential** de cet utilisateur (UI, MCP `optio_create_work`, travail planifié) reçoit toute
  clé fournisseur trouvée (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`), donc la clé
  `optio-frontier`, quel que soit `CLAUDE_AUTH_MODE` (`pi-provider-secrets.ts`, `pooled-agent-env.ts`,
  `task-worker.ts`). OpenCode demande aussi `ANTHROPIC_API_KEY` (`opencode.ts`). Les tâches de `dispatch.sh`
  qui portent un `credential` ne reçoivent que lui. Un `podSecrets` qui nomme la ligne la reçoit aussi (lecture
  de `task-worker.ts`).
- Pas de parade côté nom ou portée : le sélecteur de claude-code n'accepte que `CLAUDE_CODE_OAUTH_TOKEN`,
  `ANTHROPIC_API_KEY` et `CLAUDE_VERTEX_PROJECT_ID`, et toute ligne qu'il accepte sous le nom
  `ANTHROPIC_API_KEY` (portée `user` du propriétaire, ou `global`) est aussi trouvée par la recherche de Pi
  (`agent-credential-service.ts`, `secret-service.ts`). `CLAUDE_CODE_OAUTH_TOKEN` échappe à Pi, mais son envoi
  à la passerelle avec la clé bearer de la connexion privée n'est pas prouvé : non retenu.
- Exposition : bornée par les budgets de la clé (0,80 USD / 24 h, 1,10 USD / 7 j). Que Pi envoie cette clé à
  la passerelle ou à `api.anthropic.com` n'est pas prouvé.
- Consigne tant qu'aucun garde-fou n'existe : toute tâche Pi envoie le `credential` `optio-pi` ; aucune tâche
  OpenCode pour cet utilisateur.
- Unités : le plafond validé est 10 EUR TTC par mois, soit 8,49 USD hors taxes dans le contrat (TVA 20 %,
  frais de change 3 %, 1 EUR = 1,05 USD). La borne nominale d'un mois de 31 jours à Paris est 6,60 USD. La
  limite de la Console Anthropic à 8 USD vaut environ 9,4 EUR TTC avec ces mêmes hypothèses.
- Passerelle : l'en-tête `x-api-key` l'emporte sur le jeton bearer
  (`apiKey.location.expression`). La transformation `request.remove` retire les deux identifiants du client
  avant que l'identifiant du fournisseur soit posé.
- Portée : les deux réglages valent pour **tous** les consommateurs de la passerelle. Les clients en bearer
  seul (LibreChat, Pi : preuve du 30/11) ne changent pas. Un client qui envoie un bearer valide **et** un
  `x-api-key` vide ou étranger doit recevoir 401 (attendu par la lecture de l'expression, non essayé). Au 01/12,
  aucun client lu dans kube-ops et agent-harness n'envoie `x-api-key` à la passerelle. Après le déploiement,
  contrôler les 401 par consommateur.
- Preuve locale du 30/11 : image de prod (digest de `resources.yaml`, version 1.7.0), faux fournisseur
  local, clés factices.
  - Bearer `optio` + `x-api-key` `optio-frontier` sur `code/frontier` : 200.
  - `optio` seul sur `code/frontier` : 403.
  - Troisième requête frontier, après 1,20 USD débités : 429.
  - `optio` sur `text/strong` pendant ce blocage : 200.
  - En amont : seule la clé du fournisseur arrive (MiniMax en bearer, Anthropic en `x-api-key`), aucune
    clé client.
  - Sans la transformation, la clé `x-api-key` du client partait chez MiniMax.

  Reste à prouver en production : un ticket opus canari, puis `api_key=optio-frontier` dans les journaux
  de la passerelle.
- Retour arrière :
  1. Retirer `OPTIO_FRONTIER_CREDENTIAL_ID` : les tickets opus attendent.
  2. Revert du commit.
  3. Supprimer la ligne privée `ANTHROPIC_API_KEY`, **avant** toute suppression de `CLAUDE_AUTH_MODE`.
     Sans `CLAUDE_AUTH_MODE`, Optio passe en mode `api-key` et injecterait cette clé dans toutes les tâches.

## Vérification

1. Dernier Job : `bash scripts/kubectl-ro.sh logs -n optio job/<job>` doit montrer trois lignes
   `SYNC_STATUS=PASS <NOM> unchanged|written`. `SYNC_STATUS=FAIL` : lire le nom d'erreur, sans valeur.
2. Lancer une exécution privée puis lire les journaux de la passerelle (`just investigate agentgateway`).

## Symptômes

| Réponse de la passerelle | Cause | Action |
|---|---|---|
| `no API Key found` | Ni `x-api-key` ni jeton bearer. | Vérifier que la connexion privée exporte la clé et que le pod l'envoie. |
| `invalid credentials` | La clé lue n'est pas une clé de la passerelle. `x-api-key` l'emporte sur le bearer (PLT-607) : une ancienne valeur dans `ANTHROPIC_API_KEY` masque la clé bearer. | Vérifier les lignes `OPTIO_GATEWAY_KEY` et `ANTHROPIC_API_KEY` (prochain passage du CronJob) et que le pod n'envoie pas un autre identifiant. |
| 403 sur `code/frontier` | Tâche opus authentifiée avec la clé `optio` : pas de credential `optio-frontier`, ou Claude Code n'a envoyé que le bearer. | Vérifier `metadata.agentOptions.credential` de la tâche et `OPTIO_FRONTIER_CREDENTIAL_ID` du dispatcher. |
| 429 sur une tâche opus | Budget `optio-frontier-*` atteint. Seules les tâches opus attendent la fin de la fenêtre (00:00 UTC, ou jeudi 00:00 UTC pour le budget hebdomadaire). | Aucune action ; ne pas déplacer le frontier sur la clé `optio`. |

## Retour arrière

1. Revenir sur le commit qui a introduit les lignes privées (PR de branche `claude/`, `just check`,
   fusion, Argo).
2. Supprimer ensuite les trois lignes privées (`OPTIO_GATEWAY_URL`, `OPTIO_GATEWAY_KEY`,
   `CLAUDE_AUTH_MODE`) de l'utilisateur et désactiver la connexion privée.
   Le retour Git seul ne suffit pas : sans cette étape, les lignes et la connexion restent actives.
3. Vérifier qu'une exécution privée reprend la connexion de l'instance.
