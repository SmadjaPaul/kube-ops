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
| Chaque exécution reçoit `OPTIO_CREDENTIAL_SECRET` = HMAC de la portée {workspace, owner, dépôt} : même valeur pour la revue et le worker | `apps/api/src/services/git-access-env.ts:109-121`, `git-credential-scope.ts:53-59` |
| Le jeton obtenu est un jeton d'installation limité au dépôt, sans réduction de permissions : il écrit | `apps/api/src/services/github-app-service.ts:108-118` |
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

- Namespace `factory-review`, sans ServiceAccount Optio. Un CronJob déterministe (« runner », même image que
  le dispatcher) lit les tâches de revue enregistrées, puis crée un Job par revue. Son rôle est limité à
  `create` `jobs`, `get`/`list` `pods` et `pods/log` dans ce namespace.
- Le pod du Job : image Pi épinglée par digest, `automountServiceAccountToken: false`, `emptyDir` seulement,
  aucun volume partagé, UID non root, système de fichiers racine en lecture seule.
- Conteneur d'initialisation : récupère le dépôt au SHA exact avec un jeton en lecture seule (App relecteur,
  `contents: read`), vérifie `git rev-parse HEAD` = `head`, produit `pr-<n>.diff` = `git diff <base>...<head>`.
  Les consignes (`AGENTS.md`, catalogue) viennent du commit `base`, jamais de la PR. Le jeton ne passe pas au
  conteneur principal.
- Conteneur principal : lanceur Pi en rôle `pr-reviewer`, sans jeton GitHub. Une NetworkPolicy Cilium limite
  la sortie à Agentgateway, avec une clé virtuelle propre aux revues.
- Verdict : le runner lit les journaux du pod du Job avec son propre compte, vérifie l'enveloppe et le
  verdict, puis publie la revue avec l'App relecteur. Aucun worker ne partage ce pod ni ce namespace.

Gestes de Paul pour B : seconde App GitHub (relecteur, `pull_requests: write`, `contents: read`), clé
virtuelle Agentgateway des revues, merge des manifestes (chemins réservés : RBAC, NetworkPolicy).

## Preuve RUNTIME

La preuve d'isolation porte sur la revue elle-même, pas sur sa signature. `scripts/optio/review-isolation-proof.mjs`
la juge sur des lectures fournies (aucun appel réseau, aucune valeur de secret) :

- tâches Optio du dépôt (`/api/tasks`), couvrant toute la vie du pod et de ses volumes ;
- `kubectl-ro.sh get pods -n optio -o json`, valeurs `env[].value` retirées (le script refuse sinon) ;
- `kubectl-ro.sh get pvc -n optio -o json` ;
- clés publiques des enveloppes.

PROVEN seulement si tout tient :

1. la revue a une enveloppe `pr-reviewer` valide, est terminée (`completed`), sans `controllerAccess` ;
2. son nonce n'apparaît sur aucune autre tâche ;
3. son pod existe, porte `optio.isolation` et `optio.network-policy=restricted`, sans jeton Kubernetes,
   sans `hostPath`, sans `shareProcessNamespace`, avec le ServiceAccount `optio-agent` ;
4. aucune variable de jeton d'écriture (`OPTIO_CREDENTIAL_SECRET`, `OPTIO_GIT_*`, `GITHUB_TOKEN`) dans le pod,
   et aucune clé d'écriture dans l'env d'exécution (`runWriteCredential`) ;
5. toutes les tâches qui ont tourné sur ce StatefulSet sont des revues signées ; aucun autre pod n'a la même
   clé d'isolation ;
6. le pod et ses volumes sont plus récents que la plus vieille tâche listée (historique complet).

Avec Optio 0.26.4, le point 4 échoue toujours : la preuve rend NOT_PROVEN (`run_write_credential`), comme
attendu. Le test `tests/harness/optio-review-isolation-test.sh` couvre chaque règle (19 cas).

Pour l'option B, la même preuve s'applique au pod du Job : il n'a tourné qu'une revue, et sa spécification
ne contient aucun jeton. Le runner l'exécute avant de publier.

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
