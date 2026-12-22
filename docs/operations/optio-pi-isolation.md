# Optio : isolation des revues Pi et preuve RUNTIME (PLT-676)

Conclusion : dans Optio 0.26.4, une revue ne peut pas être isolée du worker sur l'identité GitHub. Toute
exécution reçoit de quoi obtenir le même jeton d'installation, en écriture, que le worker du même dépôt.
Un pod de revue séparé est possible ; une identité séparée ne l'est pas. Le merge par script reste donc
désactivé (`"apply": false` dans `pi-merge-policy.json`). Pour fermer le risque, la revue doit tourner hors
d'Optio, dans un Job Kubernetes dédié (option B), ou Optio doit être corrigé en amont.

Une signature d'enveloppe prouve que le dispatcher a créé une revue. Elle ne prouve pas que la ligne de
verdict lue dans les journaux vient de cette revue.

## Constats dans le code d'Optio 0.26.4

Source : `jonwiggins/optio`, tag `v0.26.4`, commit `e8abde4` (celui que cite `values.yaml`). Lecture du
code, sans essai sur le cluster, sauf mention.

| Constat | Preuve |
|---|---|
| Un pod (StatefulSet) par couple (dépôt, clé d'isolation), partagé entre tâches ; aucun réglage « un pod par tâche » | `apps/api/src/services/repo-pool-service.ts:578`, `apps/api/src/db/schema.ts:500-511` |
| Clé d'isolation = sha256(workspace, owner, but, profil) ; profil = `settings`, `podSecrets`, `agentOptions` de la tâche | `apps/api/src/services/pod-isolation.ts:15-50` |
| `POST /api/tasks` accepte `podSecrets` (liste de noms) : une liste propre aux revues donne une autre clé, donc un autre pod | `apps/api/src/routes/tasks.ts:194-199` |
| `taskType: "review"` est réservé aux sous-tâches ; `POST /api/tasks` ne l'accepte pas | `apps/api/src/db/schema.ts:173`, `apps/api/src/services/review-service.ts:124-130` |
| Les tâches d'un pod partagent UID 1001, `/workspace`, `/home/agent` (PVC) et l'espace de processus | `apps/api/src/services/k8s-workload-service.ts:662-678`, `repo-pool-service.ts:362` |
| La sortie de l'agent part dans `/home/agent/optio/runs/<id>/output.ndjson`, que l'API relit ; aucun contrôle d'intégrité | `packages/container-runtime/src/run-protocol.ts:161`, `:310-327` |
| `OPTIO_CREDENTIAL_SECRET` = HMAC de la portée {workspace, owner, dépôt} : même valeur pour la revue et le worker. Il est écrit **en valeur littérale dans la spécification du pod** (env de démarrage du pod, `POD_ENV_KEYS`) et dans l'env de chaque exécution : quiconque lit la spécification complète du pod lit ce secret | `apps/api/src/services/git-access-env.ts:109-121`, `repo-pool-service.ts:52-80`, `git-credential-scope.ts:53-59` |
| Le jeton servi est d'abord le jeton OAuth de l'utilisateur ou un PAT quand la tâche a un owner, sinon un jeton d'installation limité au dépôt, sans réduction de permissions : il écrit | `apps/api/src/services/github-token-service.ts:33-90`, `github-app-service.ts:108-118` |
| Les revues natives d'Optio (`/api/pr-reviews`) ont leur propre clé d'isolation (but `review`, sans owner), donc un pod séparé ; elles reçoivent la même App en écriture | `apps/api/src/workers/pr-review-worker.ts:434`, `:464-482` |
| Un seul ServiceAccount d'agent (`optio-agent`, sans jeton monté) et une seule GitHub App par déploiement | `helm/optio/templates/api-deployment.yaml:123-124`, `agent-service-account.yaml:14` |
| `controllerAccess` vaut `off` par défaut ; seul un réglage explicite donne les outils contrôleur | `apps/api/src/services/agent-environment-service.ts:382`, `controller-mcp.ts:264` |
| La tâche garde le nom de son pod (`containerId`) | `apps/api/src/db/schema.ts:144` |

Sur le cluster (lecture seule) : un seul pod Optio pour kube-ops ; revues et workers y tournent ensemble.
`dispatch.sh` crée les revues sans `podSecrets` ni `settings`.

## Exigences du lanceur (agent-harness#137), vérifiées

| Exigence | Verdict |
|---|---|
| Revue dans un pod qui n'a jamais exécuté de tâche d'écriture du dépôt : sinon une tâche voisine (UID 1001) peut écrire dans `output.ndjson` de la revue | confirmé par le code (`run-protocol.ts:161`) ; non essayé |
| Clé d'isolation propre aux revues : `podSecrets` propres, ou `taskType` review | `podSecrets` : possible. `taskType` : non, refusé par `POST /api/tasks` |
| Contrôle du libellé `optio.isolation` du pod de revue par le script de merge | possible : libellé posé par Optio, lisible par `kubectl-ro.sh get pods` ; repris par la preuve ci-dessous |
| Jamais de `controllerAccess` sur les workers | défaut `off` confirmé ; la preuve refuse une tâche du pod qui l'aurait |
| `maxAgentsPerPod=1` réduit sans fermer | confirmé : une exécution à la fois, mais même pod, même PVC, fichiers des exécutions précédentes |
| Registre nonce → tâche côté dispatcher | à faire au câblage ; la preuve refuse un nonce présent sur plusieurs tâches |

Le libellé `optio.isolation` ne suffit pas seul. Un pod réservé aux revues isole les revues des workers,
mais la revue reçoit toujours la clé de jeton GitHub en écriture. Le lanceur retire le shell au rôle
`pr-reviewer`, mais c'est une barrière logicielle dans le même pod, pas une isolation.

## Options

| Option | Isole le pod | Identité séparée | Secret partagé | Coût | Retour arrière |
|---|---|---|---|---|---|
| A. Optio, `podSecrets` propres aux revues | oui | non | oui (`OPTIO_CREDENTIAL_SECRET`) | nul | retirer `podSecrets` du dispatcher |
| A'. Second workspace Optio pour les revues | oui | non (même App) | portée différente, même App en écriture | nul | supprimer le workspace |
| B. Job Kubernetes de revue, hors Optio | oui, un pod par revue | oui | non | nul (cluster existant) | supprimer le namespace |
| C. Correctif amont d'Optio (jeton réduit en lecture pour le but `review`) | oui | partiel | non | temps de maintien d'un fork | revenir à l'image amont |

Recommandation : B. C'est la seule option qui remplit les quatre conditions de Paul sans fork d'Optio. A
reste utile tout de suite pour séparer les pods (moins de surface), mais ne lève pas `"apply": false`.

### Option B : Job de revue

Deux namespaces, pour qu'un droit de créer des Jobs ne donne accès à aucun secret du runner.

- `factory-review-control` : la porte de revue `factory-review-gate` (PLT-768). Le CronJob `review-runner`,
  retiré par PLT-1002, y détenait la clé de l'App relecteur et la clé privée Ed25519 des enveloppes (Secrets de
  ce namespace, jamais ailleurs). Le dispatcher ne signe pas les enveloppes de ce chemin.
- `factory-review` : uniquement les pods des Jobs de revue. Seul Secret présent : la clé Agentgateway des
  revues. Le Role du runner y donne `create` sur `jobs` et `configmaps`, `get`/`list` sur `pods` et
  `get` sur `pods/log` : un Job qu'il crée ne peut monter aucun autre Secret, puisqu'il n'y en a pas.

Remise des données, sans jeton dans le pod de revue :

1. Le runner obtient de l'App relecteur un jeton d'installation limité au dépôt et à `contents: read`, dans
   son propre pod. Il récupère `head` et `base`, vérifie `head`, puis calcule `pr-<n>.diff` (`base...head`).
2. Il construit un paquet : le diff, les fichiers modifiés lus à `head` (données), et les consignes lues à
   `base` (`AGENTS.md`, `CLAUDE.md`). Les fichiers de consignes de `head` (`AGENTS.md`, `CLAUDE.md`, `.pi/`,
   `.claude/`, `.agents/`) n'y entrent que comme lignes du diff, jamais comme consignes. Le paquet tient dans
   une ConfigMap (1 Mio au plus, garde propre à `review-bundle-render.sh`, indépendante du plafond dur de 1500 lignes
   et 50 fichiers de `pr-scope-check`) ; au-delà, pas de revue.
3. Le Job monte cette ConfigMap en lecture seule. Le pod n'a qu'un conteneur, aucun jeton GitHub ni
   Kubernetes. Sa CiliumNetworkPolicy (par pod, donc pour tout le pod) n'autorise que DNS et Agentgateway.
4. Pour publier, le runner obtient un second jeton de la même App, limité à `pull_requests: write`. Les deux
   jetons ne quittent jamais le pod du runner. Une seconde App n'apporte rien tant que la clé reste dans ce
   seul pod.

Verdict : le runner lit les journaux du pod du Job avec son propre compte. Il vérifie l'enveloppe, le
verdict et la preuve du Job (ci-dessous), puis publie la revue. Aucun worker ne partage ce pod ni ces
namespaces.

Gestes de Paul pour B : App relecteur (`pull_requests: write`, `contents: read`), clé Agentgateway des
revues générée dans le cluster (merge d'une PR), paire Ed25519 du runner, merge des manifestes (chemins
réservés : RBAC, NetworkPolicy).

## Preuve RUNTIME

La preuve d'isolation porte sur la revue elle-même, pas sur sa signature. `scripts/optio/review-isolation-proof.mjs`
la juge sur des lectures fournies (aucun appel réseau, aucune valeur de secret) :

- tâches Optio du dépôt (`/api/tasks`), couvrant toute la vie du pod et de ses volumes ;
- un **résumé** des pods, filtré dans le même tube que la lecture, sans fichier brut. La spécification complète
  contient `OPTIO_CREDENTIAL_SECRET` en clair : elle ne doit jamais être écrite, affichée ni transmise.

  ```bash
  bash scripts/kubectl-ro.sh get pods -n optio -l managed-by=optio -o json | jq '{items: [.items[] | {
    name: .metadata.name, creationTimestamp: .metadata.creationTimestamp, labels: .metadata.labels,
    serviceAccountName: .spec.serviceAccountName, automountServiceAccountToken: .spec.automountServiceAccountToken,
    shareProcessNamespace: .spec.shareProcessNamespace, hostNetwork: .spec.hostNetwork, hostPID: .spec.hostPID,
    hostIPC: .spec.hostIPC,
    volumes: [.spec.volumes[]? | {name, type: ((keys - ["name"])[0]), claimName: .persistentVolumeClaim.claimName}],
    containers: [(.spec.containers[]? | . + {kind: "container"}), (.spec.initContainers[]? | . + {kind: "init"}),
                 (.spec.ephemeralContainers[]? | . + {kind: "ephemeral"})
      | {name, kind, env: [.env[]? | {name, from: (.valueFrom // {} | keys[0])}],
         envFrom: [.envFrom[]? | {secret: .secretRef.name, configMap: .configMapRef.name}]}]}]}' >pods-summary.json
  ```

  Le script refuse tout champ hors de ce résumé, dont toute valeur d'environnement ;
- `bash scripts/kubectl-ro.sh get pvc -n optio -o json | jq '{items: [.items[] | {name: .metadata.name,
  creationTimestamp: .metadata.creationTimestamp}]}'` ;
- clés publiques des enveloppes.

PROVEN seulement si tout tient :

1. la revue a une enveloppe `pr-reviewer` valide, est terminée (`completed`), sans `controllerAccess` ;
2. son nonce n'apparaît sur aucune autre tâche ;
3. son pod existe, n'a pas été recréé depuis le démarrage de la revue (`creationTimestamp` ≤ `startedAt`, dates
   analysées et non comparées comme chaînes ; Optio remet `startedAt` et `containerId` à zéro quand il remet
   une tâche en file, le publicateur n'accepte donc qu'un verdict daté après `startedAt`), porte `optio.isolation` et
   `optio.network-policy=restricted`, sans jeton Kubernetes, avec le ServiceAccount `optio-agent`, sans hôte
   ni espace de processus partagé ;
4. volumes `persistentVolumeClaim` ou `emptyDir` seulement (ni `secret`, ni `projected`), aucun conteneur
   éphémère, aucun `envFrom`, aucune variable lue d'un Secret, aucune variable de jeton d'écriture ;
5. aucune clé d'écriture dans l'env d'exécution (`runWriteCredential`) et une liste de tâches prouvée
   complète (`taskListComplete`) ;
6. toutes les tâches du StatefulSet sont des revues signées ; aucune tâche démarrée n'a perdu son
   `containerId` ; aucun autre pod n'a la même clé d'isolation ;
7. le pod et ses volumes sont plus récents que la plus vieille tâche listée.

En ligne de commande, la politique est celle d'Optio 0.26.4 et n'est pas réglable : le point 5 échoue
toujours, la preuve rend NOT_PROVEN. Le test `tests/harness/optio-review-isolation-test.sh` juge chaque règle
avec la politique cible, par l'API du module (30 cas).

La preuve d'un Job de l'option B est différente et reste à écrire avec le runner : pod créé par le Job de
cette revue (`ownerReferences`), un seul conteneur, ServiceAccount `review-job` sans jeton, volumes
`configMap` et `emptyDir` seulement, une seule variable lue d'un Secret (`factory-review-llm`), et
`kubectl auth can-i` négatif pour `review-job`.

Preuve finale attendue au niveau RUNTIME, sur un canari :

- une revue réelle rend PROVEN ;
- un worker canari écrit une fausse ligne `FACTORY_REVIEW_VERDICT` dans ses propres journaux : le publicateur
  ne publie rien ;
- `kubectl auth can-i` montre qu'aucun compte d'`optio` n'écrit dans `factory-review`.

## Lots

1. Isolation par `podSecrets` dans `dispatch.sh` (option A), registre nonce → tâche : après #2235.
2. Option B : manifestes `factory-review` (namespace, RBAC, NetworkPolicy), runner, image : PR sur chemins
   réservés, après accord de Paul sur B.
3. Publicateur (`pi-review-publish.sh`) : appelle la preuve et ne publie qu'un verdict PROVEN.
4. Levée de `"apply": false` : PR de Paul, après la preuve RUNTIME du canari.
