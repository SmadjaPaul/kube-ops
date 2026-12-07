# Identité agent-operator : défaut kubectl-ro et renouvellement du jeton (PLT-420, PLT-421, PLT-422)

Décision D-2026-11-22-02 (matrice `agent-access-matrix.json` de homelab-infra, écarts F1, F2, F3).

OKE (`oracle-a1`) : le renouvellement automatique du jeton de 24 h se fera dans le cluster (CronJob, puis Doppler
`identity/agt`), selon la décision D-2026-11-23-04 de homelab-infra `docs/decisions.md` (homelab-infra#758). Pas encore
déployé : d'ici là, `scripts/agent-operator-oke-token.sh --provision` par Paul reste le seul geste ; il reste ensuite le
recours d'urgence. Cette page couvre le homelab ; ses gestes ne changent pas.

## PLT-420 (F1, F6) : fait dans ce dépôt

- `scripts/kubectl-ro.sh` : `KUBECTL_RO_IDENTITY` vaut `agent` par défaut. Copie agent absente, expirée ou refusée par l'API :
  exit 2, raison sur stderr, aucune commande lancée, aucun repli sur la copie opérateur. Le mode `auto` n'existe plus (refusé, exit 64).
  `KUBECTL_RO_IDENTITY=operator` reste le retour arrière explicite. OKE (`--cluster oracle-a1`) et le mode in-cluster sont inchangés.
- Tests : `tests/agent-guard/secret-helpers-test.sh` (défaut agent, pas de repli, `auto` refusé, `operator` explicite),
  `tests/agent-guard/agent-operator-token-renew-test.sh`.
- homelab-infra `AGENTS.md` : `just kubectl` et `just kube-access-check` (identité opérateur) : Paul et les agents admins du Mac (D-2026-12-07-06).

Retour arrière : exporter `KUBECTL_RO_IDENTITY=operator` (immédiat, par session), ou revert de la PR.

## Renouvellement quotidien du homelab : abandonné (D-2026-12-07-06, PLT-756)

Tranché le 07/12/2026 :

- **Administration locale mandatée** (agent lancé par Paul sur son Mac) : aucun renouvellement. La voie unique est le
  kubeconfig opérateur canonique : `cd homelab-infra && just kubectl <args>` (homelab) et `bash scripts/oke-admin.sh kubectl <args>`
  (OKE, NetBird connecté), avec la session Doppler personnelle de Paul ou une identité admin dédiée. Aucune ne dépend du jeton de 24 h.
- **Identité limitée `agent-operator`** (homelab) : elle reste, pour les usages limités et non administratifs. Son jeton est émis
  à la demande, par Paul ou par un agent admin mandaté qui en a besoin :
  `AGENT_TOKEN_DURATION=24h bash scripts/agent-operator-token.sh --provision`, puis `bash scripts/kubectl-ro.sh auth whoami`.
  Jeton expiré : `kubectl-ro.sh` échoue fermé (exit 2), sans repli.
- **La tâche launchd de renouvellement n'est pas installée** (constat du 07/12 sur le Mac) et ne le sera pas.
  `scripts/agent-operator-token-renew.sh`, `scripts/launchd/dev.smadja.agent-operator-token-renew.plist` et
  `tests/agent-guard/agent-operator-token-renew-test.sh` sont du code mort : suppression en PR séparée.
- Si une automatisation non supervisée a besoin d'une lecture permanente du homelab, elle reçoit une identité technique
  dédiée renouvelée sans le Mac (modèle du CronJob OKE). Elle n'hérite jamais de la voie administrateur.
- OKE : le CronJob `agent-token-renewer` (D-2026-11-23-04) ne change pas.

## PLT-421 (F2) : bloqué par un mandat

Jetons de service Doppler en lecture par config (`agents/prd`), créés par OpenTofu. Il faut l'accord de Paul pour (a) un jeton
d'administration Doppler limité au projet dans ARC, ou (b) l'admission de la racine `doppler` en apply (PLT-299). Rien n'est
modifiable dans ce dépôt avant cette décision.

## PLT-422 (F3) : geste de Paul requis

Créer la GitHub App `atlas-tech` (compte de Paul) : permissions `contents`, `pull_requests`, `actions`, `checks` en write, jamais
`administration` ; l'installer sur les dépôts choisis ; générer une clé privée par exécutant. Ensuite un agent range la clé dans
Doppler, bascule `gh` sur le jeton d'installation d'1 h et ajuste les règles de branche. Preuve attendue : une PR ouverte et mergée
par l'App, auteur des commits = le bot.


Repli (24/11/2026) : la limite de 10 projets Doppler empêche de créer le projet `agent-access` ; le rôle est tenu par l'environnement isolé `identity/agt`. Lecture par `kube-preflight.sh` : second jeton de lecture dans `~/.claude-worker/doppler-token-agent-access` (le jeton de service des agents est limité à `infrastructure`).
