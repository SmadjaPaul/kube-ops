# Optio : Job Kubernetes de revue Pi, hors d'Optio (PLT-676, option B)

État réel : **aucun lanceur de Job de revue n'existe dans ce dépôt.** La porte `factory-review-gate` (PLT-768) porte
les revues. Elle exécute le relecteur dans son propre pod (`scripts/optio/factory-review-run.mjs`), sans créer de
Job : voir `docs/operations/optio-pi-merge.md`. Cette page décrit ce qui reste de l'option B, l'étude de
`docs/operations/optio-pi-isolation.md`.

Historique : le CronJob `review-runner` devait lancer ces Jobs ; resté suspendu, il a été retiré avec son compte, son Role
et ses scripts par PLT-1002 (#2854). La procédure d'activation est dans l'historique Git de cette page.

## Deux namespaces

- `factory-review-control` : les CronJobs `factory-review-gate` et `factory-merge`. Leurs pods ne montent aucun jeton
  Kubernetes. La porte lit la clé de son App (`factory-review-gate-app`) et sa clé Agentgateway (`factory-review-gate-llm`).
  `factory-merge` lit la clé de la sienne (`factory-merge-app`). Les deux tirent leur image avec `factory-review-ghcr-pull`.
- `factory-review` : réservé aux pods des Jobs de revue. Aucun code du dépôt n'en crée. Restent le compte `review-job`, la
  politique réseau, la clé Agentgateway `factory-review-llm` et l'identifiant de tirage de l'image.

## Job d'une revue

L'admission existe et est testée, mais rien ne crée de Job en production. « Le lanceur » désigne
ci-dessous le programme absent qui devrait respecter ce contrat. Il récupère le dépôt au SHA exact, vérifie `head` et
dépose dans une ConfigMap de `factory-review` :

- `pr.diff` : `git diff base...head` ;
- `task.md` : l'enveloppe `pr-reviewer` signée, puis la consigne ;
- `trusted-AGENTS.md`, `trusted-CLAUDE.md` : lus au commit de base. Les fichiers de consignes de la PR
  (`AGENTS.md`, `CLAUDE.md`, `.pi/`, `.claude/`, `.agents/`) n'y figurent que comme lignes du diff.

Les scripts qui rendaient ce paquet et le Job (`review-bundle-render.sh`, `review-job-render.sh`) sont retirés : plus rien
ne les appelait depuis PLT-1002. La revue passe par `factory-review-run.mjs`. La forme admise reste fixée par
`tests/harness/optio-review-job-test.sh` :

- Image : `pi.image` de `pi-release.json`, épinglée par digest. Aucun nouveau runtime.
- Pod : un conteneur, `dnsConfig` `ndots: 1` (noms résolus tels quels, compatibles avec les règles DNS
  exactes), ServiceAccount `review-job` sans RBAC, `automountServiceAccountToken: false`, aucun
  lien de service, pas d'hôte, non root, racine en lecture seule. Volumes : la ConfigMap du paquet en lecture
  seule et un `emptyDir` borné. `backoffLimit: 0`, 20 minutes au plus, suppression après 24 h.
- Conteneur `review` : rôle `pr-reviewer`, shell interdit, aucune variable GitHub ni Optio, aucun `envFrom`.
  Seule valeur lue d'un Secret : la clé Agentgateway des revues (`factory-review-llm`).

Tests : `tests/harness/optio-review-job-test.sh` (admission des Jobs) et `tests/harness/optio-review-manifests-test.sh`
(manifestes, projet et références), hors réseau.

## Manifestes

`k8s/optional/factory-review/` est synchronisé par le seul ApplicationSet `factory-review`
(`k8s/bootstrap/argocd-root/`), dans l'AppProject du même nom : deux destinations, types en liste fermée,
aucun Secret. Le test refuse toute autre référence au dossier et aux namespaces.

- deux namespaces, Pod Security `restricted` (enforce, audit, warn) ;
- ServiceAccount `review-job`, `automountServiceAccountToken: false`, sans Role ;
- CiliumNetworkPolicy `endpointSelector: {}` dans chaque namespace, aucune entrée. Les pods de revue ne
  sortent que vers le DNS (nom d'Agentgateway seulement) et Agentgateway. Les
  pods de `factory-review-control` sortent vers le DNS (trois noms GitHub), l'API Kubernetes, et `github.com`,
  `api.github.com`, `codeload.github.com` en 443 ; ceux de la porte atteignent aussi Agentgateway ;
- les règles DNS sont des noms exacts ; les pods utilisent `ndots: 1` pour qu'aucun essai par domaine de recherche ne
  soit refusé ;
- les deux namespaces sont exclus de la politique clusterwide `clusterwide-dns-kubeapi`
  (`k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml`, chemin réservé), qui
  donnerait sinon 10.0.0.0/8, l'API Kubernetes et le DNS « * » par addition. `allow-gateway-http` reste
  additif (entrée host et ingress en 80/443) : les pods de revue n'écoutent sur aucun port.

- admission : `factory-review-job-guard` (Deny, `failurePolicy: Fail`) n'admet dans `factory-review` qu'un Job de la forme
  de `tests/harness/optio-review-job-test.sh`, à l'image `pi.image`. Un changement de `pi.image` la met à jour.

## Reste du retrait (PLT-1002)

- **Registre des opérations d'Atlas** : illisible le 21/12 depuis le pod Optio (HTTP 404). L'inscription de cette ligne
  n'est pas vérifiée ici :

  | Date | Ticket | Dépôt | Opération |
  |---|---|---|---|
  | 2026-12-22 | PLT-1002 | kube-ops | supprimer le CronJob `factory-review-control/review-runner` (suspendu, aucun passage) |

- **Secrets créés à la main** pour ce CronJob (`factory-review-github-app`, `factory-review-role-key`) : aucun manifeste ne
  les cite. Leur présence dans le cluster est `NOT_TESTED` ; leur suppression revient à Paul.
- `scripts/optio/review-runner*` reste un chemin réservé de `scripts/optio/pr-scope-check.sh`, sans fichier correspondant.

## Retour arrière

Le retrait se défait par un revert de #2854. Ne pas supprimer le namespace `factory-review-control` : la porte de revue et
`factory-merge` y tournent.
