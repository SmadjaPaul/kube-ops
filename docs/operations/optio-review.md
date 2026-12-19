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
`[REVUE PR-N <tête>]` terminée sur la tête actuelle, aucune correction en cours. Tant que la tête ne change pas, une
correction finie sans résultat en appelle une autre (PLT-603). Une demande de changement sur une PR prête suit la même
règle et interdit toute revue. Une PR attend une personne, avec un commentaire sur le ticket, si la correction la
laisse en brouillon sur une nouvelle tête ou si les 3 corrections sont consommées.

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
| tout auteur sauf `SmadjaPaul` et `renovate[bot]` (factory, autre app, autre compte), et toute branche `optio/…` | aussi le périmètre de `pr-scope-check.sh` ; chemin réservé : merge réservé à Paul |
| auteur `SmadjaPaul` (Paul et agents locaux, même compte) | périmètre jugé, écarts en avertissement (`::warning`) sans refus : l'auteur ne peut pas approuver sa PR |
| `renovate[bot]`, chaque commit vérifié avec `renovate[bot]` pour committer | périmètre non appliqué ; sinon, comme une PR factory |

L'auteur (login GitHub) décide, jamais le nom de branche : il est choisi par l'auteur. Une PR `SmadjaPaul` hors
périmètre reste verte faute d'identité distincte pour les agents locaux : aucun agent ne la merge (merge réservé à
Paul), et l'avertissement le rappelle dans le journal du check.

PR de la factory refusée pour sa taille : au-dessus de 400 lignes ou 15 fichiers (fichiers générés et documentation
non comptés), seule manque la ligne « Taille justifiée : <explication> » de la description ; au-dessus du plafond dur
(1500 lignes, 50 fichiers), aucun label ni contournement, sauf la ligne « Exception plafond : génération|migration|
vendoring — <raison> », qui rend le merge réservé à Paul. Paul, ou un agent local, relit le diff, le reprend sur une
branche `claude/…` et ouvre une nouvelle PR. Une reprise qui garde un chemin
réservé reste un merge réservé à Paul, quel que soit le découpage.

### Chemin réservé : merge réservé à Paul (D-2026-11-30-05, MANDAT 42 point 1)

La tâche ouvre la PR, écrit « Merge réservé à Paul : … » dans la description et la laisse en brouillon.
Verrou étroit (PLT-609, décision de Paul du 02/12/2026, revue contradictoire comprise) : restent réservés les
workflows et `renovate.json`, la racine Argo CD (`k8s/bootstrap/`, `k8s/clusters/*/bootstrap/`, `*/argocd-root/`) et
son contrôleur (`controllers/argocd/`, route comprise), l'authentification, les secrets (`external-secrets/`,
`eso-k8s-store-guard.yaml`, manifestes de store de secrets), les fichiers RBAC (motifs de nom `rbac`, `role`, et par contenu : tout manifeste dont le patch contient
`kind: (Cluster)Role(Binding)`, ou sans patch), les
kustomizations parentes de ces dossiers, `policy/static/repo-contract.yaml` et les garde-fous d'agents : porte de merge
et liste réservée, politiques de merge, d'admission et de disjoncteur, revue (`review-runner*`, `review-job-render.sh`, `review-bundle-render.sh`, verdict, cette page),
enveloppe de rôle, `.claude/settings*`, `.optio/`, `argocd-app.yaml` et `values.yaml` d'Optio, isolation des pods d'agent, `agent-operator`, `agent-token-renewer` et `guardrails` par
cluster, `renovate.json*`. La liste exacte est `RESERVED_PATHS` de `scripts/optio/pr-scope-check.sh`. Les autres chemins suivent la revue
ordinaire, qui bloque toujours un affaiblissement d'un contrôle de sécurité ou d'une politique réseau. Renovate n'est
exempté que si chaque commit est signé, vérifié par GitHub et a `renovate[bot]` pour committer. Une liste de fichiers plus courte que
`changed_files` (plafond de l'API) refuse la PR. Un `MANDAT` reste réservé à Paul par les consignes : le check ne le
détecte pas.
Durcissement PLT-639 : sécurité, réseau, contrôleurs et previews (`k8s/infrastructure/{security,network,controllers,previews}/`,
`k8s/previews/`), `k8s/optional/lasuite*/`, ARC, exposition publique et base par cluster sont réservés en entier. Les
kustomizations de catégorie (`k8s/applications/kustomization.yaml`, `k8s/applications/*/kustomization.yaml`,
`k8s/clusters/*/kustomization.yaml`, extension `.yaml` ou `.yml`) restent réservées : l'**enregistrement** d'une nouvelle
application dans la kustomization de catégorie demande l'accord de Paul, alors que les manifestes de l'application et les
bumps d'image restent libres. Les noms `rbac`, `role`, `secretstore`, `externalsecret` (et variantes) sont inspectés
sur les `.yaml`, `.yml` et `.json`. Un `kustomization.yaml` plus profond (`k8s/clusters/x/y/`) reste libre.

### Limites connues du contrôle par nom

Le contrôle ne lit que le chemin : la revue adverse a trouvé libres les objets sensibles suivants, à nom neutre.

- `Role` / `RoleBinding` dans `k8s/applications/platform/agent-operator-access/cronjob-run.yaml`.
- `ExternalSecret` à nom neutre : `agentgateway/*-key.yaml`, `secrets.yaml`, `runtime.yaml`, `database-r2.yaml`,
  `backup-r2.yaml`, `longhorn/backup-credentials*`, `monitoring/prometheus-stack/*-secret*`,
  `database/pg-shared-homelab/*`.
- `k8s/previews/guardrails/{resourcequota,limitrange}.yaml` : couverts désormais par `k8s/previews/` (réservé).
- `k8s/optional/lasuite*/apps*.yaml` (kind `Application`) : couverts désormais par `k8s/optional/lasuite*/`.
- `NetworkPolicy` applicatives : seulement signalées par la revue, pas refusées.
- `argocd-app*.yaml` hors Optio.

Mitigation prévue : refus fondé sur le `kind:` du diff dans `factory-merge-decide.mjs` (PR suivante, PLT-639). Réserver
`k8s/previews/` (un seul commit depuis le 2026-11-01, aucun bump Renovate) et `k8s/optional/lasuite*/` (29 commits depuis
le 2026-11-01, tous d'agents ou de Paul, aucun de Renovate) est donc sans effet sur le flux Renovate ; le coût est que
les changements lasuite de la Factory passent par Paul.

Un brouillon n'est jamais relu et une PR refusée par ce seul check ne reçoit ni revue ni correction. Gestes de Paul :

1. relire le diff, puis **Approve** sur la tête actuelle ;
2. **Ready for review** : le check est rejoué et passe au vert (PR déjà prête : « Re-run jobs » sur le check) ;
3. merger. `--admin` ne sert qu'à franchir le verrou de mise à jour de la branche, tous les checks requis verts
   ([factory-merge.md](factory-merge.md), « Qui merge quoi »).

Le check lit la dernière revue de `SmadjaPaul` (approbation, retrait ou demande de changement ; un commentaire ne
compte pas). Elle doit porter sur la tête actuelle : un nouveau commit remet le check au rouge. Auto-merge activé :
refus. La tête lue par l'API doit être celle de l'événement. Revues illisibles : aucune approbation.

Un brouillon sur un chemin réservé est refusé, même approuvé. Le check est rejoué sur `converted_to_draft` et
`auto_merge_enabled` / `auto_merge_disabled`. Il **ne l'est pas** sur « Request changes » ni sur une revue écartée :
`pull_request_review` exécuterait le workflow de la branche.

**Retirer un accord : « Request changes », puis « Convert to draft », dans cet ordre.** « Convert to draft » seul
rejoue le check au rouge, mais GitHub garde l'approbation : un « Ready for review » le repasserait au vert. Après
« Request changes », il reste rouge. Le dispatch ne crée ni correction ni revue pour un brouillon que `SmadjaPaul`
a revu.

L'approbation ne lève ni la ligne « Taille justifiée : », ni le plafond dur (hors exception déclarée), ni la ligne
« Reste : ». Les workflows suivent la même règle
(D-2026-11-30-06, MANDAT 43) : Paul donne la permission `workflows` à l'App dans GitHub ; sans elle, le push sous
`.github/workflows/` est refusé.

Limites : entre le passage au vert et le merge, le check n'empêche pas un autre compte qui écrit dans le dépôt de
merger la tête approuvée ; seules les consignes REVUE et CORRECTION l'interdisent. Tout processus qui utilise le
compte de Paul peut approuver. Avec la permission `workflows`, un workflow ajouté sur une branche du dépôt peut
publier un check nommé `pr-scope-check` avec la même App GitHub Actions (`15368`) avant toute relecture : le check
requis n'est alors plus une barrière technique (non essayé).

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
exception de politique —, ou si le plafond dur (1500 lignes, 50 fichiers) est dépassé. Au-dessus de 400 lignes
(additions + suppressions) ou de 15 fichiers, il avertit (`WARN`) et refuse seulement sans ligne
« Taille justifiée : <explication> » dans la description. Fichiers générés (verrous, snapshots, fixtures) et documentation
sont exclus du compte par motifs explicites, volume exclu affiché ; changements sensibles (identité, permissions,
sécurité, réseau, stockage, sauvegardes) signalés même à faible volume ; configuration invalide : code 2. Les merges
automatiques (`pi-merge.sh`, `factory-merge`) l'appellent avec `--strict` : ancienne politique, sans exclusion ni
assouplissement. Sinon il écrit `OK`. Ses tests sont `tests/harness/optio-pr-scope-check-test.sh` et
`tests/harness/optio-pr-gate-test.sh`.

## Retour arrière

Désactiver le travail « Orchestrateur des tickets Linear ». Revenir sur un merge : revert de la PR.
