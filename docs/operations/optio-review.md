# Optio : revue, correction et merge des PR kube-ops (PLT-515)

L'orchestrateur ([optio-intake.md](optio-intake.md), point 7) crée pour chaque PR d'une tâche privée :
une tâche de revue quand les checks sont verts, qui merge ou bloque ; une tâche de correction (3 au plus)
quand ils échouent. Ces tâches passent par la passerelle (`text/strong`). Un merge part en production par
Argo CD (risque accepté, MANDAT 30).

## Réglages du dépôt dans Optio

Revue, merge automatique et reprise automatique **désactivés**. Dans Optio 0.26.4, la surveillance des PR
écrit le nouvel état des checks avant que le moteur ne le compare à l'ancien : la revue `on_ci_pass` ne se
déclenche pas (constaté le 26/11 : PR mergées sans revue), alors que le merge automatique, lui, agit.

## Ce qui bloque un merge

- Les checks requis par le ruleset de `main` et l'état brouillon (GitHub les impose).
- La revue met en brouillon la PR qu'elle refuse.
- Le check `pr-scope-check` (ci-dessous). La revue des code owners n'est **pas** exigée et n'est pas à ajouter
  (D-2026-11-29-03) : le paramètre `require_code_owner_review` de
  `docs/platform/kube-ops-main-ruleset.json` n'est pas à appliquer.

Une PR refusée reçoit une tâche de correction (3 au plus par PR, échecs de checks compris). La correction pousse
puis repasse la PR en prête : la nouvelle tête est relue. Condition lue par `dispatch.sh` : PR en brouillon, revue
`[REVUE PR-N <tête>]` terminée sur la tête actuelle, aucune correction créée depuis. Une PR attend une personne si la
correction la laisse en brouillon ou si les 3 corrections sont consommées.

## Ce que la CI joue

Le check requis `v1-contract` lance `npm run check`. Depuis PLT-624, ce script joue aussi la liste CI
`scripts/check-bash-tests-ci.list` : les onze tests `tests/harness/optio-*-test.sh`, les neuf tests de
vérification après merge et de livraison (`post-merge-decision`, `post-merge-verify`,
`post-merge-revert`, `verify-revision`, `verify-delivery`, `app-test-contract`, `affected-tests`,
`velero-node-boot-wait`, `velero-skipped-volumes-alert`) et, depuis PLT-632, les treize contrats de
sauvegarde, de stockage et de mise à l'échelle (`keda-backup-window`,
`mealie-stirling-pdf-keda-scale-to-zero`, `opencode-keda-scale-to-zero`,
`immich-ml-keda-scale-to-zero`, `longhorn-servicemonitor`, `longhorn-tier-restore-runbook`,
`fleet-mysql-backup-precheck`, `backup-audit`, `agentgateway-cost-catalog`, `invoice-backup`,
`restic-backup-contract`, `cnpg-cluster-allowlist`, `db-storage-tier-guard`) et, depuis PLT-633, les
sept tests des gardes d'accès des agents (`kubectl-rw-exec`, `investigation-read-path`,
`kubectl-ro-session`, `kubectl-ro-in-cluster`, `agent-memory-entry`, `agent-e2e-run`,
`polyfin-backup-coverage-contract`). Une CI verte prouve donc le contrat de ces tests, et pas
seulement les sous-checks npm.

Le contrôle `scripts/check-bash-tests-ci-contract.sh` refuse une entrée de cette liste absente de
`scripts/check-bash-tests.list` (la porte locale, `just check`) ou inexistante : la CI ne peut pas jouer un
test que la porte locale ignore, ni un fichier absent du dépôt. Le test
`tests/harness/check-bash-tests-ci-contract-test.sh` refuse de même qu'un des quatre groupes ci-dessus
disparaisse de la liste CI.

## Check `pr-scope-check`

`.github/workflows/pr-scope-check.yaml` (`pull_request_target` : code et script de la base, jamais de la PR) appelle
`scripts/optio/pr-gate.sh` sur chaque PR vers `main`, à chaque commit et à chaque modification de la description :

| PR | Contrôle |
|---|---|
| toutes | une description « Part of PLT-n » exige une ligne « Reste : … » |
| factory (auteur `homelab-optio-factory[bot]` ou branche `optio/…`) | aussi le périmètre de `pr-scope-check.sh` |
| autres (Renovate, Paul, agents locaux) | périmètre non appliqué |

PR de la factory refusée pour son périmètre : aucun label ni contournement. Paul, ou un agent local, relit le diff,
le reprend sur une branche `claude/…` et ouvre une nouvelle PR ; les chemins CODEOWNERS restent à Paul.

### État : check requis

Depuis le 29/11 vers 22:06 UTC, le ruleset `27341423` de `main` exige `docs-required`, `pr-scope-check`,
`v1-contract` et `workflow-integrity` (App `15368`). Lecture :

```bash
gh api repos/SmadjaPaul/kube-ops/rulesets/27341423 \
  --jq '.rules[]|select(.type=="required_status_checks").parameters.required_status_checks'
```

Retour arrière : retirer ce seul contexte, sans toucher aux autres règles (jeton administrateur du dépôt) :

```bash
gh api repos/SmadjaPaul/kube-ops/rulesets/27341423 |
  jq '{name,target,enforcement,conditions,bypass_actors,rules}
      | (.rules[]|select(.type=="required_status_checks").parameters.required_status_checks)
        |= map(select(.context!="pr-scope-check"))' |
  gh api -X PUT repos/SmadjaPaul/kube-ops/rulesets/27341423 --input -
```

### Rejouer le check

Modifier la description de la PR (événement `edited`), sans commit. **Ne pas fermer puis rouvrir** :
`branch-cleanup.yml` peut supprimer la branche d'une PR fermée sans merge, et Renovate traite une PR fermée
comme refusée.

```bash
n=<numéro>
body=$(gh api "repos/SmadjaPaul/kube-ops/pulls/$n" --jq '.body // ""') &&
  jq -n --arg b "$body" '{body: ($b + "\n\n<!-- rejeu pr-scope-check -->")}' |
  gh api -X PATCH "repos/SmadjaPaul/kube-ops/pulls/$n" --input - --silent
```

Prouvé le 29/11 (22:03-22:06 UTC) sur 13 PR : #2170 (Renovate) et #2181 (factory) en succès, #2152 et #2183
refusées.

Une PR ouverte sans le check reste bloquée ; cette commande les liste :

```bash
gh pr list -R SmadjaPaul/kube-ops --state open --limit 100 --json number,statusCheckRollup \
  --jq '.[]|select(any(.statusCheckRollup[];.name=="pr-scope-check")|not)|.number'
```

## Contrôle déterministe

Les chemins réservés et la taille du diff sont aussi contrôlés par un script déterministe et testé,
`scripts/optio/pr-scope-check.sh` : il lit la sortie de `gh pr view N --json files` (aucun appel réseau) et
refuse la PR, avec une raison par ligne, si elle touche un chemin réservé — la liste de la consigne REVUE dans
[optio-intake.md](optio-intake.md), plus les manifestes rbac, role, rolebinding, store de secrets ou
exception de politique —, si le diff dépasse 400 lignes (additions + suppressions) ou si elle touche plus de
15 fichiers ; sinon il écrit `OK`. Ses tests sont `tests/harness/optio-pr-scope-check-test.sh` et
`tests/harness/optio-pr-gate-test.sh`.

## Retour arrière

Désactiver le travail « Orchestrateur des tickets Linear ». Revenir sur un merge : revert de la PR.
