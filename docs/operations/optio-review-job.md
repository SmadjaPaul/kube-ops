# Optio : Job Kubernetes de revue Pi, hors d'Optio (PLT-676, option B)

Option retenue pour isoler les revues Pi (étude : `docs/operations/optio-pi-isolation.md`, PR #2246). Chaque
revue tourne dans un Job neuf du namespace `factory-review`. Le pod a un seul conteneur, sans jeton
Kubernetes ni GitHub et sans volume partagé ; il lit un paquet en lecture seule, lié au SHA. Le tout reste
désactivé : Argo synchronise les manifestes (lot 5a), le CronJob est suspendu (activation au lot 5d), les
Secrets de l'App et de la clé de rôle sont créés par Paul, jamais par Argo ni par un agent. PLT-1002 : le
CronJob suspendu `review-runner`, son compte, son Role et ses scripts sont retirés ; la porte de revue
`factory-review-gate` (PLT-768) porte les revues.

## Deux namespaces

- `factory-review-control` : le CronJob `review-runner`, seul détenteur de la clé de l'App relecteur et de la
  clé privée Ed25519 des enveloppes.
- `factory-review` : les pods des Jobs de revue seulement. Seul Secret : la clé Agentgateway des revues. Le
  runner n'y a que `create` sur `jobs` et `configmaps`, `get`/`list` sur `pods`, `get` sur `pods/log` : un
  Job qu'il crée ne peut monter aucun autre Secret.

## Lots

| Lot | Contenu | État |
|---|---|---|
| 1 | `scripts/optio/review-job-render.sh` : rendu du Job d'une revue, testé | #2248 |
| 2 | `k8s/optional/factory-review/` (dormant) : deux namespaces en Pod Security `restricted`, comptes de service sans jeton, Role du runner, CiliumNetworkPolicy en refus par défaut ; paquet en ConfigMap immuable liée à son empreinte (`review-bundle-render.sh`), namespace du Job figé | cette PR |
| 2b | CronJob `review-runner` suspendu (jeton projeté explicite, `ndots: 1`), décisions du runner testées (`scripts/optio/review-runner.mjs` : choix des PR, relecture du paquet, preuve du Job, publication) ; `run` refuse tant que l'enchaînement n'est pas câblé | cette PR |
| 3 | agent-harness : entrée `review-job.mjs` du rôle `pr-reviewer` dans l'image Pi existante (lit `/work`, écrit une ligne `FACTORY_REVIEW_VERDICT`) | agent-harness, lot PLT-672 |
| 4 | clé Agentgateway des revues (générée dans le cluster, comme `optio-pi-key.yaml`) et entrée d'Agentgateway depuis `factory-review` | PR agentgateway, merge de Paul |
| 5a | projet Argo `factory-review`, ApplicationSet, admission des Jobs ; CronJob suspendu (PLT-683) | merge de Paul |
| 5b | enchaînement réel de `run` : `runCycle` (testé avec entrées-sorties factices) et `review-runner-io.mjs` (GitHub, Kubernetes, git, signature) ; refuse sans Secret monté | #2298 |
| 5c | `RUNNER_COMMIT` épinglé sur le merge de #2298 (5b), Secrets montés en lecture seule (`factory-review-github-app`, `factory-review-role-key`), relecteur `homelab-optio-reviewer[bot]` dans `reviewers` ; CronJob toujours `suspend: true`, `apply: false` ; `review-runner-io.mjs` : délai réseau, pagination, auteur de la revue | cette PR, merge de Paul |
| 5d | `suspend: false` après confirmation de Paul que les Secrets existent et un canari de revue relu ; levée de `apply` ensuite | PR séparée, merge de Paul |

## Job d'une revue (lot 1)

Le runner récupère le dépôt au SHA exact dans son propre pod, avec un jeton de l'App relecteur limité au
dépôt et à `contents: read`. Il vérifie `head` et dépose dans une ConfigMap de `factory-review` :

- `pr.diff` : `git diff base...head` ;
- `task.md` : l'enveloppe `pr-reviewer` signée, puis la consigne ;
- `trusted-AGENTS.md`, `trusted-CLAUDE.md` : lus au commit de base. Les fichiers de consignes de la PR
  (`AGENTS.md`, `CLAUDE.md`, `.pi/`, `.claude/`, `.agents/`) n'y figurent que comme lignes du diff.

`scripts/optio/review-bundle-render.sh` en fait une ConfigMap `immutable: true` de `factory-review` : clés
autorisées seulement (fichiers ordinaires, ni lien ni sous-dossier), texte UTF-8, 1 000 000 octets au plus
(au-delà, pas de revue). Le dossier source ne peut pas être un lien symbolique ; le contenu passe par des
fichiers, jamais par la ligne de commande. L'empreinte est le sha256 des lignes `<clé>\0<sha256 du contenu>`,
clés triées, jointes par un saut de ligne : elle se recalcule sans dépendre d'un encodeur JSON. Le nom vaut
`review-bundle-<16 premiers caractères>`. Le Job reçoit l'empreinte (`--bundle-sha256`, annotation et
`FACTORY_BUNDLE_SHA256`) et monte ce nom : un contenu différent porte un autre nom, et une ConfigMap immuable
ne change pas. Avant usage, le runner relit la ConfigMap créée et vérifie `immutable: true` et l'empreinte
recalculée ; l'entrée `review-job.mjs` recalcule l'empreinte des fichiers de `/work` et s'arrête si elle
diffère de `FACTORY_BUNDLE_SHA256` (lots 2b et 3).

`review-job-render.sh` rend, sans appel réseau, le Job qui monte ce paquet, toujours dans `factory-review`
(namespace figé). Contrat de l'entrée `review-job.mjs` (agent-harness #147) : l'enveloppe signe `base` = merge-base de la PR, et
`FACTORY_REVIEW_MERGE_BASE` reçoit la même valeur (le pod n'a pas git ; une seule valeur, signée), `FACTORY_BUNDLE_SHA256` l'empreinte, `FACTORY_TRUSTED_DIR` le montage `/work`,
`FACTORY_TASK_ID` le nom du Job ; `task.md` vaut « ligne d'enveloppe, saut de ligne, consigne ». Un vecteur
partagé (`d35043d2…`) fixe l'empreinte d'un paquet type des deux côtés ; sinon le Job s'arrête (code 78). Le runner vérifie la signature
de l'enveloppe avant l'appel ; le script contrôle que l'enveloppe désigne ce dépôt, cette PR, cette tête et
cette base.

- Image : `pi.image` de `pi-release.json`, épinglée par digest. Aucun nouveau runtime.
- Pod : un conteneur, `dnsConfig` `ndots: 1` (noms résolus tels quels, compatibles avec les règles DNS
  exactes), ServiceAccount `review-job` sans RBAC, `automountServiceAccountToken: false`, aucun
  lien de service, pas d'hôte, non root, racine en lecture seule. Volumes : la ConfigMap du paquet en lecture
  seule et un `emptyDir` borné. `backoffLimit: 0`, 20 minutes au plus, suppression après 24 h.
- Conteneur `review` : rôle `pr-reviewer`, shell interdit, aucune variable GitHub ni Optio, aucun `envFrom`.
  Seule valeur lue d'un Secret : la clé Agentgateway des revues (`factory-review-llm`).

Tests : `tests/harness/optio-review-job-test.sh` (Job et paquet) et `tests/harness/optio-review-manifests-test.sh`
(manifestes, projet et références), hors réseau.

## Manifestes (lots 2 et 5a)

`k8s/optional/factory-review/` est synchronisé par le seul ApplicationSet `factory-review`
(`k8s/bootstrap/argocd-root/`), dans l'AppProject du même nom : deux destinations, types en liste fermée,
aucun Secret. Le test refuse toute autre référence au dossier et aux namespaces.

- deux namespaces, Pod Security `restricted` (enforce, audit, warn) ;
- ServiceAccounts `review-job` et `review-runner`, `automountServiceAccountToken: false` ; le CronJob du
  runner montera un jeton projeté explicite (lot 2b) ;
- Role `review-runner` dans `factory-review` seulement : `create`/`get`/`list`/`watch` sur `jobs`,
  `create`/`get` sur `configmaps`, lecture des `pods` et `get` sur `pods/log` ; ni Secrets, ni suppression, ni
  modification ;
- CiliumNetworkPolicy `endpointSelector: {}` dans chaque namespace, aucune entrée. Les pods de revue ne
  sortent que vers le DNS (nom d'Agentgateway seulement) et Agentgateway. Le runner sort vers le DNS (trois
  noms GitHub seulement), l'API Kubernetes, et `github.com`, `api.github.com`, `codeload.github.com` en 443 ;
- les règles DNS sont des noms exacts ; les pods du namespace utilisent `ndots: 1` (le Job de revue dès
  maintenant, le CronJob du runner au lot 2b) pour qu'aucun essai par domaine de recherche ne soit refusé ;
- les deux namespaces sont exclus de la politique clusterwide `clusterwide-dns-kubeapi`
  (`k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml`, chemin réservé), qui
  donnerait sinon 10.0.0.0/8, l'API Kubernetes et le DNS « * » par addition. `allow-gateway-http` reste
  additif (entrée host et ingress en 80/443) : les pods de revue n'écoutent sur aucun port.

## Runner (lot 2b) — retiré par PLT-1002

Ce lot est conservé pour mémoire ; le code du relecteur n'existe plus (voir plus bas).

CronJob `review-runner` (`factory-review-control`), **suspendu** : ServiceAccount sans montage automatique,
jeton Kubernetes projeté explicitement (une heure, monté en lecture seule), `ndots: 1`, image `pi.image`,
racine en lecture seule. Un conteneur d'initialisation clone `main` (dépôt public, chemins réservés au merge
de Paul). Le conteneur d'initialisation récupère un **commit épinglé** (`RUNNER_COMMIT`), jamais une branche :
un merge sur `main` ne s'exécute pas avec les clés du runner avant qu'une PR ne déplace l'épingle. Aucun Secret
monté ; `run` refuse (code 3) tant que le lot 5 n'est pas fusionné.

Décisions de `scripts/optio/review-runner.mjs`, toutes sans réseau et testées
(`tests/harness/optio-review-runner-test.sh`) :

| Étape | Règle | Refus |
|---|---|---|
| `plan` | PR d'un dépôt `policy`, ouverte, sur la base `main`, auteur worker, branche `optio/…` du dépôt, prête, checks verts, SHA complets ; aucun Job pour cette tête et aucune revue déjà publiée sur cette tête (les Jobs disparaissent après 24 h) ; deux revues par passage au plus | `not_open`, `wrong_base`, `already_started`, `already_reviewed`, `pass_limit`… |
| `bundle` | ConfigMap relue : `immutable: true`, aucune donnée binaire, clés autorisées, empreinte recalculée égale à l'attendue, à l'annotation et au nom, namespace `factory-review` | `bundle_*` |
| `proof` | paquet relu au moment de la preuve : empreinte égale à celle reçue par le Job (le runner reste seul garant du diff et des consignes `trusted-*`) ; Job relu = UID retourné à sa création, spécification complète identique au rendu (défauts du serveur retirés par une liste fermée : tout autre champ compte, `args`, sondes, `lifecycle`, `items`, `subPath`, `hostAliases`, `restartPolicy`, `workingDir`…), annotations identiques ; pod au seul propriétaire ce Job (même UID), spécification complète identique au rendu ; pod réussi sans redémarrage ; Job réussi une fois | `job_*`, `pod_*` |
| `publish` | préalables : preuve PROVEN de ce Job et même UID ; enveloppe du paquet relue et **signature vérifiée** (rôle `pr-reviewer`, cette PR, empreinte du reste) ; PR relue ouverte sur `main`, même tête, même merge-base que celle du Job, égale à la base signée. Puis une seule ligne `FACTORY_REVIEW_VERDICT`, jugée par le **contrat complet** (`checkVerdictRecord`, même code qu'agent-harness), datée entre le démarrage et la fin du pod (et pas dans le futur). `approve` → APPROVE, `request_changes` → REQUEST_CHANGES, `abstain` → COMMENT, sur `commit_id` = tête. Tout champ manquant : code 2, rien n'est publié | `verdict_*`, `envelope_*`, `job_not_proven`, `head_moved`, `base_moved` |

`pi-merge.sh` refait le même contrôle de contrat avant tout merge. `role-envelope.mjs` et
`review-verdict-check.mjs` sont des copies identiques des fichiers de `main` et de #2251.

## Politique de lancement, qualification et registre (PLT-683)

Un lancement du relecteur (Job manuel `bash scripts/kubectl-rw.sh run-cronjob factory-review-control cronjob/review-runner`, ou passage du CronJob une fois actif) n'est jamais soumis à l'accord de Paul : il est autorisé par cette politique déterministe, vérifiée par du code et des tests.

| Condition | Contrôle |
|---|---|
| Périmètre | Dépôts de `pi-release.json` avec `factory_merge: policy`, où l'App relecteur est installée. PR ouverte, prête, base `main`, branche du dépôt lui-même, checks verts. Auteur et branche : les workers et `optio/` de `pi-merge-policy.json`, plus la liste explicite `review_scope` (auteurs, préfixes de branche). `review_scope` n'élargit que la revue ; `pi-merge.sh` exige toujours un worker pour fusionner. |
| Identité | Job manuel : `agent-operator` seul, via `run-cronjob` (`cronjob-run.tsv`). La VAP `agent-operator-cronjob-run` impose le pod template du CronJob de Git, `parallelism` et `completions` à 1, `backoffLimit`, `activeDeadlineSeconds` et `ttlSecondsAfterFinished` égaux à ceux du CronJob. |
| Déduplication | Nom du Job déterministe `review-<PR>-<tête12>-<empreinte du dépôt>` : tout second lancement (CronJob ou manuel, même simultané) reçoit 409 du serveur. `planReviews` écarte une PR dont un Job du même nom ou de mêmes étiquettes existe, ou dont la revue est déjà publiée pour cette tête ; `concurrencyPolicy: Forbid` couvre le CronJob ; un doublon de candidat dans un passage est écarté. |
| Preuve | Aucune revue publiée sans `PROVEN` (Job et pod du Job créé par ce runner, spécification identique au rendu) et sans enveloppe signée relue. |
| Trace | La sortie du Job (JSON : revues, outcomes, ignorées) est citée dans le ticket Linear. |

**Qualification du relecteur** (cette étape) : le relecteur est qualifié sur une PR existante admise par `review_scope`, même non créée par la Factory. Elle prouve l'App, les Secrets, la clé de l'enveloppe, le Job isolé, la preuve et la publication. Le **cycle complet Factory** (worker Optio ouvre la PR, relecteur, `pi-merge.sh`, merge) relève de PLT-641 et du dispatcher ; `review_scope` se réduit alors aux workers.

**Registre** : après publication d'une revue `APPROVE`, le runner (ServiceAccount `review-runner`, seul droit d'écriture, hors de portée du worker et d'`agent-operator`) ajoute une entrée à la ConfigMap `factory-review-registry` de `factory-review-control`, clé `registry.json` : tableau d'objets `{repo, pr, head, base_sha, review_task_id, envelope_sha256, envelope_nonce, expires_at}`, tous champs obligatoires, `repo` en nom court, `expires_at` en UTC `...Z` (6 h). Les entrées expirées sont retirées à chaque écriture. Le dispatcher lit via `kubectl-ro` (`dispatch.sh --pi-merge-registry FILE`). Si l'écriture échoue après publication, le passage sort en code 4 et la revue reste publiée sans entrée ; la PR est ensuite écartée (`already_reviewed`), l'entrée n'est pas réécrite et la tête n'est pas fusionnable par le dispatcher (échec fermé) jusqu'à un nouveau push. Le côté lecteur (`dispatch.sh --pi-merge-registry`) est livré par le couloir 5 (PLT-641), hors de cette PR.

## Préalables à l'activation (lot 5)

- Release de l'image Pi avec la clé publique du runner : sans elle, `review-job.mjs` s'arrête
  (`role_envelope_unverifiable`, code 78). La clé va dans `pi.review_keys` =
  `[{"id": "review-runner-1", "spki": "<clé publique>"}]`, champ lu par `review-job.mjs` seul
  (`review_keys` de `factory/role-release.json`, agent-harness#152), puis `pi.image` de `pi-release.json` pointe
  sur cette image (PR kube-ops). Jamais dans `pi.role_keys` : le lanceur Optio exigerait alors une enveloppe
  signée sur toute tâche Pi, que `dispatch.sh` ne produit pas, et la clé du runner pourrait signer des tâches
  Optio.

- Admission (livrée au lot 5a) : le Role du runner peut créer n'importe quel Job dans `factory-review`. La
  ValidatingAdmissionPolicy `factory-review-job-guard` (Deny, `failurePolicy: Fail`, projet `infrastructure`)
  n'admet qu'un conteneur à l'image `pi.image` et à la commande `review-job.mjs` (sans `args`, `lifecycle` ni
  sonde), le ServiceAccount `review-job` sans jeton, les volumes ConfigMap `review-bundle-*` et `emptyDir`,
  et la seule variable lue du Secret `factory-review-llm`. Un changement de `pi.image` la met à jour.
- Projet Argo (livré au lot 5a) : l'Application vit dans le projet `factory-review`, limité aux namespaces
  `factory-review` et `factory-review-control`.

## Gestes du propriétaire pour activer (dans l'ordre)

Les lots 5a, 5b et 5c sont déjà fusionnés dans `main` (#2297, #2298 et #2300 ; durcissements #2310, #2312 et #2314). Leur merge et la présence des manifestes ne prouvent pas la réconciliation Argo ni l'existence des Secrets. Aucun nouveau merge de ces lots n'est nécessaire.

Avant toute création de credential, depuis le checkout `homelab-infra`, utiliser uniquement `just kubectl` et vérifier en lecture seule que l'Application générée `infra-factory-review` est `Synced` et `Healthy`, que `review-runner` existe et que `.spec.suspend` vaut `true`. Si l'Application ou le CronJob manque, si l'état Argo n'est pas sain, ou si le CronJob n'est pas suspendu, arrêter ici. Ces vérifications n'activent rien.

```bash
just kubectl -n argocd get application infra-factory-review -o jsonpath='{.status.sync.status}{" / "}{.status.health.status}{"\n"}'
just kubectl -n factory-review-control get cronjob review-runner -o jsonpath='{.spec.suspend}{"\n"}'
```

Les lectures et créations de Secrets ci-dessous s'exécutent depuis `homelab-infra` via `just kubectl`, qui charge le kubeconfig opérateur validé. Ne jamais afficher le contenu des Secrets. Les commandes de création suivantes sont des gestes réservés à Paul; elles ne sont pas exécutées par cette procédure de préparation.

1. **Confirmer l'état GitOps** selon les commandes ci-dessus. Si l'Application est saine et le CronJob suspendu, continuer. Les PR de l'option B (#2248, #2253, #2259, #2260), les lots 5a à 5c (#2297, #2298, #2300) et leurs durcissements sont déjà fusionnés. Ne pas les merger à nouveau.
2. **Créer l'App GitHub relecteur.** Dans GitHub, Settings, Developer settings, GitHub Apps, New GitHub App :
   nom `homelab-optio-reviewer`, sans webhook. Permissions : Pull requests en lecture et écriture, Contents
   en lecture, Metadata en lecture. L'installer sur les dépôts `factory_merge: policy` de `pi-release.json`.
   Générer une clé privée, puis :

   ```bash
   just kubectl -n factory-review-control create secret generic factory-review-github-app \
     --from-file=private-key.pem=<chemin de la clé téléchargée> \
     --from-literal=app-id=<App ID> --from-literal=installation-id=<Installation ID>
   shred -u <chemin de la clé téléchargée>
   ```

   Le runner en tire deux jetons courts, qui ne quittent jamais son pod : `contents: read` pour récupérer le
   dépôt, `pull_requests: write` pour publier la revue.
3. **Créer la paire Ed25519 des enveloppes de revue :**

   ```bash
   openssl genpkey -algorithm ed25519 -out role-key.pem
   openssl pkey -in role-key.pem -pubout -outform DER | base64     # clé publique, à transmettre
   just kubectl -n factory-review-control create secret generic factory-review-role-key --from-file=role-key.pem=role-key.pem
   shred -u role-key.pem
   ```

   La clé publique part dans la release de l'image Pi (`review_keys` de `factory/role-release.json`,
   `compile-optio-manifest.mjs --review-keys`, côté agent-harness, identifiant `review-runner-1`) par une PR
   agent ; la clé privée n'existe que dans ce Secret.
4. **Clé Agentgateway des revues :** aucun geste manuel. La configuration et le générateur du lot 4 sont déjà
   dans `main` (#2260); Argo doit créer cette clé. La réconciliation et l'existence du Secret ne sont pas
   prouvées par la PR. Clé `review-pi` : `text/strong` seul,
   budget 10 000 000 jetons/24 h, `Block`, aucun modèle payant ; accès entrant depuis `factory-review`
   seulement. Vagues Argo : générateur -6, ExternalSecret -5, Deployment 0. Le Secret de revue
   `factory-review-llm` doit exister dans `factory-review` une fois l'Application réconciliée.
5. **Vérifier**, en lecture seule et sans exposer de données : `just kubectl -n factory-review-control get secrets -o name` doit inclure `factory-review-github-app` et `factory-review-role-key`; `just kubectl -n factory-review get secrets -o name` ne doit contenir que `factory-review-llm`.
6. **Canari contrôlé** : seulement après que l'App et les deux Secrets sont confirmés, qu'une release de l'image Pi contient la clé publique `review-runner-1`, que `pi.image` pointe sur cette release et qu'une vraie PR admissible existe, Paul lance un Job unique depuis le checkout `kube-ops` avec le wrapper borné. Cela crée un Job et publie une revue GitHub sur la PR; ce geste n'est pas une lecture seule.

   ```bash
   bash scripts/kubectl-rw.sh run-cronjob factory-review-control cronjob/review-runner
   ```

   Vérifier que le verdict est lié au SHA exact, publié par `homelab-optio-reviewer[bot]` et lisible par `pr-gate.sh`. Aucun commit ni push du runner. Tant qu'aucun canari n'a été relu, le runner reste suspendu.
7. **Activer** (lot 5d, PR distincte, non préparée ici) : ne définir `suspend: false` qu'après le canari relu et la décision de poursuivre. `"apply": false` reste en place dans `pi-merge-policy.json` jusqu'à une preuve RUNTIME complète et un changement distinct par Paul. Le runner ne doit pas être activé si l'App, un des Secrets ou la preuve du canari manque.

## Déclencheur dormant retiré (PLT-981, PLT-1002)

`review-runner` était le seul déclencheur périodique de la revue Pi dans ce dépôt. `suspend: true` depuis le
lot 2b, il ne déclenchait rien : le planificateur ne créait aucun Job. PLT-981 a instruit le retrait, PLT-1002
l'a fait dans Git ; la porte de revue `factory-review-gate` (PLT-768) porte désormais les revues.

**Registre illisible** le 21/12 depuis le pod Optio : Atlas est privé, `docs/registre-operations.md` n'est pas
lisible (réponse HTTP 404). Le retrait du CronJob par Argo est une suppression : il demande une entrée dans le
registre des opérations d'Atlas et l'accord de Paul (chemin réservé). Ligne à inscrire au registre avant de
déclarer l'action finie :

| Date | Ticket | Dépôt | Opération | Preuve avant | Preuve après |
|---|---|---|---|---|---|
| 2026-12-21 | PLT-1002 | kube-ops | supprimer le CronJob `factory-review-control/review-runner` (`suspend: true`, aucun passage) | STATIC : `suspend: true` dans `k8s/optional/factory-review/review-runner-cronjob.yaml` | RUNTIME : Argo `Synced` à la révision, CronJob absent du cluster, compte `review-runner` absent |

Ce que le retrait emporte : `review-runner-cronjob.yaml` (109 lignes) et `review-runner-rbac.yaml` (67 lignes),
le compte `review-runner` de `serviceaccounts.yaml`, leurs entrées dans `kustomization.yaml`, la ligne
`factory-review-control/review-runner` de `k8s/infrastructure/security/agent-operator/cronjob-run.tsv`,
l'entrée correspondante de la VAP `agent-operator-cronjob-run` et son Role/RoleBinding de
`cronjob-run-infra.yaml`, les assertions de `tests/harness/optio-review-manifests-test.sh`, puis le code du
relecteur (`scripts/optio/review-runner*.mjs`) et ses tests (`tests/harness/optio-review-runner-test.sh`,
`tests/harness/review-runner-cycle.mjs`). `scripts/optio/factory-review-run.mjs` reste : la porte de revue
l'utilise. `factory-review-gate` et `factory-merge` ne montaient ni le compte `review-runner`, ni ses Secrets, ni
son Role : ils gardent la politique réseau de base et les ExternalSecrets partagés. Sans CronJob de référence,
`run-cronjob` n'a plus de pod template admis : la revue Pi n'a plus de chemin de lancement dans ce dépôt. Les
sondes Optio de PLT-739 et PLT-699 ne sont pas dans Git (interface Optio) : aucune ligne ici.

## Retour arrière

Lots 1 à 3 : retirer les fichiers, rien ne tourne. Après activation : retirer le chemin de l'ApplicationSet,
puis supprimer les namespaces `factory-review` et `factory-review-control`, avec leurs Secrets (geste de Paul).
