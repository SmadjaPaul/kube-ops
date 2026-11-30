# Optio : Job Kubernetes de revue Pi, hors d'Optio (PLT-676, option B)

Option retenue pour isoler les revues Pi (étude : `docs/operations/optio-pi-isolation.md`, PR #2246). Chaque
revue tourne dans un Job neuf du namespace `factory-review`. Le Job n'a ni jeton Kubernetes ni jeton GitHub
dans le conteneur de revue, et aucun volume partagé. Le diff est lié au SHA, et les consignes viennent du
commit de base. Le tout reste désactivé : aucun appelant, aucun manifeste synchronisé par Argo, aucun secret
créé.

## Lots

| Lot | Contenu | État |
|---|---|---|
| 1 | `scripts/optio/review-job-render.sh` : rendu du Job d'une revue, testé | cette PR |
| 2 | `k8s/optional/factory-review/` : namespace, comptes de service, RBAC, CiliumNetworkPolicy, CronJob `review-runner` suspendu ; script du runner en essai par défaut | PR suivante |
| 3 | agent-harness : entrée `review-job.mjs` du rôle `pr-reviewer` dans l'image Pi existante (lit `/work`, écrit une ligne `FACTORY_REVIEW_VERDICT`) | agent-harness, lot PLT-672 |
| 4 | clé Agentgateway des revues (générée dans le cluster, comme `optio-pi-key.yaml`) | PR agentgateway, merge de Paul |
| 5 | activation : chemin `k8s/optional/factory-review` dans un ApplicationSet, CronJob non suspendu | PR de Paul, après les gestes |

## Job d'une revue (lot 1)

`review-job-render.sh` rend, sans appel réseau, le Job d'une revue à partir de `pi-release.json`, du dépôt,
de la PR, des têtes et de l'enveloppe `pr-reviewer` signée. Le runner vérifie la signature avant l'appel ;
le script contrôle que l'enveloppe désigne bien ce dépôt, cette PR, cette tête et cette base.

- Image : `pi.image` de `pi-release.json`, épinglée par digest, pour les deux conteneurs. Aucun nouveau
  runtime.
- Pod : ServiceAccount `review-job` sans RBAC, `automountServiceAccountToken: false`, aucun lien de service,
  pas d'hôte, non root, racine en lecture seule, `emptyDir` bornés seulement. `backoffLimit: 0`, 20 minutes au
  plus, suppression après 24 h.
- Conteneur d'initialisation `fetch` : seul à monter le Secret du jeton GitHub. Ce jeton est un jeton
  d'installation de l'App relecteur, `contents: read`, créé par le runner pour ce seul Job. `fetch` récupère
  `head` et `base`, vérifie que HEAD vaut `head`, écrit `pr-<n>.diff` (`base...head`) et copie
  `AGENTS.md`, `CLAUDE.md` et `README.md` **du commit de base** dans `/work/trusted`. Les valeurs passent par
  l'environnement, jamais dans le script.
- Conteneur `review` : rôle `pr-reviewer`, shell interdit, `/work` en lecture seule, aucune variable GitHub ni
  Optio. Seul secret : la clé Agentgateway des revues (`factory-review-llm`).

Tests : `tests/harness/optio-review-job-test.sh` (hors réseau).

## Gestes du propriétaire

Aucun secret n'est créé par les PR. Trois gestes, à faire après le merge du lot 2 (le namespace existe alors).

### 1. App GitHub relecteur

Dans GitHub, Settings, Developer settings, GitHub Apps, New GitHub App :

- nom `homelab-optio-reviewer`, sans webhook ;
- permissions : Pull requests en lecture et écriture, Contents en lecture, Metadata en lecture ;
- installée sur les dépôts `factory_merge: policy` de `pi-release.json`.

Générer une clé privée, puis :

```bash
kubectl -n factory-review create secret generic factory-review-github-app \
  --from-file=private-key.pem=<chemin de la clé téléchargée> \
  --from-literal=app-id=<App ID> --from-literal=installation-id=<Installation ID>
shred -u <chemin de la clé téléchargée>
```

Le runner l'utilise pour deux jetons courts : `contents: read` pour `fetch`, et `pull_requests: write` pour
publier la revue. Ajouter ensuite `homelab-optio-reviewer[bot]` à `reviewers` dans `pi-merge-policy.json` (PR,
merge de Paul).

### 2. Clé Agentgateway des revues

Pas de geste manuel : le lot 4 ajoute un générateur `llm-factory-review` dans `agentgateway`, sur le modèle de
`optio-pi-key.yaml`. Il comprend le bloc de clé dans `config.yaml` (`text/strong`, budget en jetons, `Block`),
la ligne du Role `eso-k8s-agentgateway-reader` et l'ExternalSecret `factory-review-llm` dans
`factory-review`. Geste de Paul : merger cette PR.

### 3. Paire Ed25519 des enveloppes de revue

```bash
openssl genpkey -algorithm ed25519 -out role-key.pem
openssl pkey -in role-key.pem -pubout -outform DER | base64     # clé publique, à publier
kubectl -n factory-review create secret generic factory-review-role-key --from-file=role-key.pem=role-key.pem
shred -u role-key.pem
```

La clé publique part dans la release de l'image Pi (`compile-optio-manifest.mjs --role-keys`, côté
agent-harness, identifiant `review-runner-1`). La clé privée n'existe que dans ce Secret : ni Git, ni Doppler,
ni pod Optio.

## Retour arrière

Lots 1 à 3 : retirer les fichiers, rien ne tourne. Après activation : retirer le chemin de l'ApplicationSet,
puis supprimer le namespace `factory-review` et ses deux Secrets (geste de Paul).
