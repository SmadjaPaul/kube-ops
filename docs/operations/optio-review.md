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

Une PR mise en brouillon attend une personne. Une PR corrigée après un refus n'est pas relue automatiquement.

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

### Rendre le check requis (une fois, après le merge du workflow)

1. Prouver que le check passe sur de vraies PR : une PR de Renovate, une PR hors factory, une PR de la factory.
2. Une PR ouverte avant le merge n'a pas le check et resterait bloquée. Le déclencher sur chacune (fermer puis
   rouvrir, ou nouveau commit), puis vérifier que cette commande ne liste rien :

   ```bash
   gh pr list -R SmadjaPaul/kube-ops --state open --limit 100 --json number,statusCheckRollup \
     --jq '.[]|select(any(.statusCheckRollup[];.name=="pr-scope-check")|not)|.number'
   ```

3. Ajouter le seul contexte, sans toucher aux autres règles (jeton administrateur du dépôt) :

   ```bash
   gh api repos/SmadjaPaul/kube-ops/rulesets/27341423 |
     jq '{name,target,enforcement,conditions,bypass_actors,rules}
         | (.rules[]|select(.type=="required_status_checks").parameters.required_status_checks)
           |= (. + [{context:"pr-scope-check",integration_id:15368}] | unique_by(.context))' |
     gh api -X PUT repos/SmadjaPaul/kube-ops/rulesets/27341423 --input -
   ```

Retour : la même commande avec `map(select(.context!="pr-scope-check"))`.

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
