# Optio — routage du travail vers les fournisseurs de modèles

Namespace `optio`, chart `oci://ghcr.io/jonwiggins/optio` 0.30.0, Argo CD.
Ce document décrit par où passe chaque exécution d'Optio vers l'API de modèles.
Exploitation générale : `docs/operations/optio.md`.

## Deux chemins de connexion

| Propriétaire du travail | Connexion | Sortie du pod d'agent |
|---|---|---|
| Utilisateur Optio configuré (travail privé, propriétaire « moi ») | passerelle in-cluster | Agentgateway (Service `agentgateway`, port 4000) |
| Organisation | connexion d'instance | API Anthropic (jeton d'abonnement) |

## Travail privé : l'Agentgateway

1. Le CronJob `optio-secret-sync` (`secret-sync.yaml`, toutes les 15 min) écrit **trois lignes privées**
   (portée `user`, pour un seul utilisateur Optio) dans le magasin chiffré d'Optio :
   - `OPTIO_GATEWAY_URL` : URL de l'Agentgateway (`http://agentgateway.agentgateway.svc.cluster.local:4000`) ;
   - `OPTIO_GATEWAY_KEY` : clé virtuelle de l'Agentgateway (Secret `optio-llm`, aucune valeur dans Git) ;
   - `CLAUDE_AUTH_MODE` : `gateway`, écrit **en dernier** — l'URL et la clé existent donc avant qu'un
     travail cesse de recevoir la connexion d'instance.
2. Une **connexion Optio privée** exporte l'URL et la clé dans le pod d'agent : l'agent appelle
   l'Agentgateway. `CLAUDE_AUTH_MODE=gateway` est un mode qu'Optio ne gère pas, il n'injecte donc
   aucun identifiant Claude dans le pod.
3. Le travail de l'organisation garde la connexion d'instance : le pod d'agent utilise alors le jeton
   d'abonnement Claude, vers `api.anthropic.com` (liste FQDN sortante de `networkpolicy.yaml`).

## Alias de modèles de la passerelle

| Alias | Fournisseur | Usage |
|---|---|---|
| `text/strong` | DeepSeek-Flash (format Anthropic Messages, PLT-1101) | tickets mécaniques, repli du builder |
| `text/strongest` | MiniMax-M4 (même abonnement MiniMax) | route qualifiée (PLT-739) : admise, jamais choisie par défaut |
| `code/standard` | DeepSeek-Flash (même abonnement MiniMax) | tâches de ticket Pi, par défaut (PLT-909), clé `optio-pi` |
| `code/strong` | MiniMax-M4 (même abonnement MiniMax) | tâches de ticket Pi avec le label `agent:strong`, clé `optio-pi` |
| `text/fast` | MiniMax-M3.1-Flash (même abonnement MiniMax) | boucle hebdomadaire SkillOpt-Sleep (PLT-699) |
| `code/frontier` | API Claude (Anthropic) | aucun : retiré de la clé `optio` (essai de janvier 2027, PAYG de 10 EUR par mois au plus) |

L'alias est choisi **par exécution** ; chaque exécution tourne avec une fenêtre de contexte de **200k tokens**.
La clé `optio` de l'Agentgateway n'accepte que `text/fast`, `text/strong` et `text/strongest` (budgets 1 000 000 000 tokens et 2 USD / 24 h, `Block` ; le budget en dollars ne compte que `code/frontier`,
mais son dépassement bloque la clé entière).

`text/strongest` (MiniMax-M4) est une route **ajoutée, pas activée** (PLT-739) : même abonnement MiniMax, aucune
nouvelle clé, aucun achat, aucun PAYG, et aucun changement de modèle par défaut (le dispatch d'Optio et de Pi
continuent de choisir `text/strong`). Son passage en production demande une preuve réelle des droits de
l'abonnement, puis une décision de routage.

## À re-vérifier à chaque montée de version

Ce routage repose sur un comportement qu'Optio amont ne documente pas : `CLAUDE_AUTH_MODE`, la portée
`user` du magasin de secrets, l'export de la connexion privée dans le pod d'agent et le module interne
`secret-service` de l'image épinglée. Le revérifier à chaque montée de version d'Optio, avant de
considérer le routage comme acquis.

## Secrets

Aucune valeur de secret dans ce dépôt : uniquement des noms (Secret `optio-llm`, clé `ANTHROPIC_API_KEY`).
