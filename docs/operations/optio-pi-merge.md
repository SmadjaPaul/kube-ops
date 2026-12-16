# Optio : merge déterministe d'une PR de la factory (PLT-676)

`scripts/optio/pi-merge.sh` décide du merge d'une PR de la factory sans modèle. Il ne lit que des fichiers
fournis par l'appelant et refuse au moindre doute. Sans `--apply`, il n'écrit rien. Deux verrous le gardent
inerte : `scripts/optio/pi-merge-policy.json` ne déclare aucun relecteur (`no_independent_reviewer`) et porte
`"apply": false` (`apply_disabled`, tant que l'isolation des revues n'est pas prouvée). `dispatch.sh` l'appelle
en essai seulement (voir « Appelant »).

Tests : `tests/harness/optio-pi-merge-test.sh` (hors réseau, joué par `v1-contract`).

## Appelant : `dispatch.sh`, essai seul (PLT-676)

`plan_pi_merges` n'agit que pour une entrée du registre `--pi-merge-registry FILE` (un document JSON, tableau
d'entrées) : `{repo, pr, head, base_sha, review_task_id, envelope_sha256, envelope_nonce, expires_at}`, tous
les champs obligatoires, produit par le runner du relecteur. Fichier invalide : aucune décision, erreur comptée.
Sans coupe-circuit évalué à ce passage, ou sans `pi-merge.sh` à côté de `dispatch.sh` (aucun repli réseau),
aucune décision. Sont ignorées : entrée expirée, dépôt hors `pi.admit`, `head` différent de `pulls/N.head.sha`. Un dépôt suspendu
par le coupe-circuit reçoit `refuse` (`breaker_suspended`) sans lecture GitHub. Les lectures (pulls, fichiers,
revues, check-runs, règles, arbre non tronqué) utilisent `TRIAGE_GITHUB_READ_TOKEN` (alias
`GITHUB_READ_TOKEN`, format validé, en-tête dans un fichier, jamais en argument ; sans jeton valide l'appel est
sauté et le journal l'indique). `rules/branches` : un 403 dont le message dit « Upgrade to GitHub Pro » donne `[]`, toute autre erreur arrête l'entrée.
L'appel n'ajoute jamais `--apply` ; les décisions sortent dans le champ `pi_merge` du compte rendu.

## Conditions vérifiées

| Condition | Refus |
|---|---|
| Dépôt connu de `pi-release.json`, propriétaire attendu, `factory_merge: policy` | `pr_only`, `unknown_repo` |
| PR ouverte, prête, non mergée, base `main`, branche `optio/…` du dépôt, auteur parmi `workers` | `draft`, `fork`, `not_factory_author`… |
| Tête de l'API égale à `--head-sha` | `head_moved` |
| `mergeable == true` et `mergeable_state == "clean"` ; `unknown` refusé | `not_mergeable`, `not_clean` |
| Chaque check requis (`rules/branches/main` et `required_checks` de la politique) au succès sur la tête, émis par l'App attendue | `check_missing`, `check_not_green` |
| Aucun check de la tête en cours ou en échec ; liste complète (`total_count`) | `check_pending`, `check_failed` |
| `pr-scope-check.sh` au vert, liste complète (`changed_files`) | `out_of_scope` ; chemin réservé : `owner_reserved` |
| Dépôt dans `scope_repos` (la liste de chemins réservés est celle de kube-ops ; agent-harness reste borné par la liste « documentation seule ») | `scope_unknown` |
| Aucun « mandat » (sans casse) dans le titre, la description ou un nom de fichier | `owner_reserved` |
| Première version : **documentation seule**. Chaque chemin (ancien chemin d'un renommage et fichiers supprimés compris, sans casse) est `docs/**.md` hors `docs/operations/optio-*` et `docs/decisions*` (jamais `website/` : MDX et Markdown du site sont compilés en JavaScript au build) ; jamais un segment caché, une consigne d'agent ou « mandat ». Tout `k8s/**` revient à Paul : un nom de fichier ne dit pas ce qu'un manifeste contient (ClusterRoleBinding, `argocd-app.yaml` d'un autre projet, route, suppression de volume). L'élargissement à `k8s/**` demandera un contrôle du rendu (objets et champs), pas une liste de noms | `owner_reserved` |
| Chaque fichier présent à la tête est un fichier ordinaire non exécutable (`100644`) dans l'arbre Git de la tête (`--tree`, non tronqué) : lien symbolique, sous-module ou exécutable refusés | `file_mode` |
| Chaque fichier a un patch lisible (sinon binaire ou trop gros) | `patch_missing` |
| `envelope_sha256` et `envelope_nonce` du verdict = ceux enregistrés par le dispatcher (`--envelope-sha256`, `--envelope-nonce`) | `verdict_envelope_mismatch` |
| Dernière revue décisive d'un relecteur autorisé : `APPROVED` sur la tête exacte | `no_review`, `stale_review`, `review_not_approved` |
| Une seule ligne `FACTORY_REVIEW_VERDICT=` dans cette revue, au schéma `factory.review-verdict/v1` | `verdict_*` |
| Aucune demande de changement en cours de `SmadjaPaul` ni d'un autre relecteur autorisé | `owner_changes_requested`, `reviewer_changes_requested` |
| Aucun refus sur la tête (demande de changement, ou verdict autre que `approve`), même suivi d'une approbation | `head_changes_requested` |
| `task_id` du verdict = tâche de revue enregistrée par le dispatcher (`--review-task-id`) | `verdict_task_mismatch` |
| `base_sha` du verdict = merge-base de la PR (`--base-sha`) ; `null` refusé | `verdict_base_mismatch` |

Un chemin réservé n'est jamais mergé par le script, même approuvé par Paul. Un commentaire libre, une revue
`COMMENTED` ou un commentaire de PR ne comptent jamais. Un verdict publié par une identité de worker est ignoré
et marqué `"security": true` : le coupe-circuit Pi le compte comme violation de sécurité.

Le merge (`--apply`) appelle `PUT repos/<dépôt>/pulls/<n>/merge` avec `sha=<tête jugée>`. GitHub refuse si la
tête a bougé entre la décision et le merge (code 4). Le script n'utilise ni `--admin` ni contournement : les
règles de `main` s'appliquent au merge.

Ce que le script ne vérifie pas : la qualité du verdict (le relecteur peut se tromper) ; qu'un autre compte
écrive dans le dépôt entre la décision et le merge (le `sha` borne seulement la tête) ; un garde-fou d'agent
hors des chemins réservés listés (d'où `scope_repos` limité à kube-ops et agent-harness) ; la complétude des revues (l'appelant
lit toutes les pages ; fichiers et checks sont contrôlés par `changed_files` et `total_count`). Chaque fichier
d'entrée doit contenir exactement un document JSON.

## Dépôt privé sans protection serveur

`rules/branches/main` rend 403 sur un dépôt privé sans GitHub Pro (agent-harness, lu le 01/12). L'appelant
passe alors `[]`, et seulement pour ce 403 précis ; toute autre erreur de lecture arrête le passage. Les checks
requis viennent de `required_checks` de la politique, chacun lié à son App (`integration_id`). Un dépôt sans
règle ni liste déclarée est refusé (`no_required_checks`). Le jeton d'un worker peut toujours merger sans ce
script : risque accepté, non validé (D-2026-12-01-01, PLT-694).

## Contrat partagé avec agent-harness

`tests/fixtures/optio-roles-v1.json` est la copie à l'identique de `factory/contracts/optio-roles-v1.json`
(agent-harness, tête `2e67523f`) : clé publique, horloge fixe, 5 enveloppes valides, 12 invalides avec leur
raison, 3 verdicts normalisés, 11 verdicts refusés avec leur code. `tests/harness/optio-role-contract-test.sh`
vérifie, hors réseau :

- le hachage du fichier (une mise à jour du contrat exige de recopier le fichier et le hachage) ;
- `scripts/optio/role-envelope.mjs verify` : 5 acceptées avec la même charge utile et la même empreinte,
  12 refusées avec la raison exacte ; `sign` (signataire du dispatcher, clé jetable) passe la même vérification ;
- `pi-merge.sh` : les 3 verdicts relus champ pour champ, seule l'approbation mergeable ; **chacun des verdicts
  refusés** refusé avec le code exact du contrat.

Les champs du verdict sont jugés par `scripts/optio/review-verdict-check.mjs`, copie de `checkVerdictRecord`
d'agent-harness (mêmes codes : `verdict_malformed`, `verdict_task_mismatch`, `verdict_envelope_mismatch`,
`verdict_head_mismatch`, `verdict_base_mismatch`, `verdict_findings_mismatch`, `verdict_escalation_mismatch`,
`verdict_inconsistent`, `verdict_not_approve`). Le verdict doit être exactement celui que le harnais produit
(clés exactes, `findings_sha256` recalculé, nombre de constats bloquants, cohérence de l'escalade).

## Chaîne de preuve

Le verdict a un seul format : `factory.review-verdict/v1`, défini par agent-harness
(`docs/optio-pi-roles.md`, PR agent-harness#137, encore en relecture : à réaligner si le contrat change).
Trois étapes :

1. **Harnais** (agent-harness, PLT-672) : la tâche de revue Pi, lancée avec une enveloppe de rôle
   `pr-reviewer` signée par le dispatcher, écrit une ligne `FACTORY_REVIEW_VERDICT={…}` dans ses journaux
   Optio. Émission pas encore livrée.
2. **Publicateur** (lot suivant, kube-ops, sans modèle) : côté dispatcher, il lit la tâche et ses journaux
   avec l'API Optio et vérifie :
   - la signature Ed25519 de l'enveloppe (première ligne du prompt), `role` `pr-reviewer`, `repo` et `pr` de
     la PR, `head` égal à la tête actuelle, `exp` non dépassé ;
   - une seule ligne de verdict : `task_id`, `repo`, `pr`, `head_sha`, `envelope_sha256`, `envelope_nonce`
     concordants ; une ligne `FACTORY_PI_EVIDENCE` `completed` avec le même `role` et `envelope_sha256` ;
   - que la tâche n'est ni l'autrice de la PR (`optio/task-<id>`) ni un `repair` de la PR ;
   - que la tâche est celle que le dispatcher a créée et enregistrée pour cette tête, avec ce `nonce`.
     L'enveloppe seule est rejouable : elle n'est liée ni à la tâche, ni au prompt, ni à la base ;
   - que la tâche a réussi (état Optio terminé sans échec). Une évidence `completed` peut précéder une
     sortie 70 (`read_only_violation`) : l'évidence seule ne suffit pas ;
   - que `base_sha` vaut la merge-base actuelle de la PR.

   Il publie alors, avec l'App relecteur, une revue `APPROVE` (verdict `approve`, 0 bloquant, sans
   escalade) ou `REQUEST_CHANGES` sur `commit_id` = tête, dont le corps reprend la ligne
   `FACTORY_REVIEW_VERDICT=` telle quelle.
3. **Merge** (`pi-merge.sh`) : il ne lit que cette revue GitHub. Il exige l'identité du relecteur autorisé,
   `APPROVED` sur la tête exacte, et un verdict v1 concordant : `approve`, `blocking` = 0, `escalate` faux,
   `role` `pr-reviewer`, même dépôt, PR et tête, `task_id` égal à la tâche enregistrée, `base_sha` égal à
   la merge-base, `envelope_sha256` et `envelope_nonce` présents. Tout refus publié sur la tête bloque,
   même suivi d'une approbation.
   Il fait confiance à l'identité de l'auteur de la revue, pas au texte : la signature est contrôlée par le
   publicateur.

### La seconde App est indispensable dans ce montage

Worker et publicateur ne peuvent pas partager `homelab-optio-factory[bot]` :

- le worker pourrait publier lui-même une revue au bon format ;
- GitHub refuse qu'une identité approuve une PR dont elle est l'autrice. La factory ne peut donc pas poser
  `APPROVE` sur ses propres PR.

Variante sans seconde App : `pi-merge.sh` lit lui-même l'API Optio et contrôle l'enveloppe, comme le
propose agent-harness#137. Elle laisse la protection de branche aveugle à la revue, et elle ne règle pas
l'isolation (ci-dessous). Le montage par revue GitHub est retenu : la preuve devient visible et vérifiable
par GitHub, et la clé de l'App relecteur reste dans le pod du dispatcher.

Geste de Paul :

1. Créer une seconde App GitHub, par exemple `homelab-optio-reviewer`, sans webhook. Permissions :
   Pull requests en lecture et écriture, Metadata en lecture.
2. L'installer sur les dépôts `factory_merge: policy` de `pi-release.json`.
3. Placer sa clé privée dans un Secret Kubernetes du namespace du dispatcher, monté par lui seul, jamais
   dans un pod Optio.
4. Merger la PR qui ajoute `homelab-optio-reviewer[bot]` à `reviewers` (chemin réservé).

### Clé de l'enveloppe de rôle (geste de Paul, après la PR de câblage)

```bash
openssl genpkey -algorithm ed25519 -out role-key.pem
openssl pkey -in role-key.pem -pubout -outform DER | base64   # clé publique, pour agent-harness
kubectl -n <namespace du dispatcher> create secret generic optio-role-key --from-file=role-key.pem
shred -u role-key.pem
```

La clé publique part dans la release de l'image (`compile-optio-manifest.mjs --role-keys`, côté
agent-harness). La clé privée n'existe que dans ce Secret : ni Git, ni pod Optio, ni Doppler.

## Isolation : la preuve est falsifiable aujourd'hui (NOT_PROVEN)

Optio exécute les tâches d'un dépôt dans un pod partagé, sous le même utilisateur (réserve
d'agent-harness#137). Une tâche d'écriture qui tourne dans le même pod qu'une revue peut, sans y être
autorisée par son rôle :

| Moyen | Effet | Fermé par la signature ? |
|---|---|---|
| lire `.optio/task.md` de la revue | obtient l'enveloppe, son `nonce` et `envelope_sha256` : rien n'y est secret | non |
| écrire dans la sortie du processus de revue (`/proc/<pid>/fd/1`, même UID) ou le tuer | injecte une ligne `FACTORY_REVIEW_VERDICT` concordante dans les journaux de la tâche de revue | non |
| modifier l'arbre de travail, le bundle ou le lanceur s'ils sont accessibles en écriture à cet UID | change ce que la revue lit ou exécute | non |
| lire le jeton Optio de la tâche de revue | agit dans Optio au nom de la revue | non |
| lire la clé privée de l'enveloppe | impossible : elle reste dans le Secret du dispatcher | oui |

La signature prouve donc que le dispatcher a créé une tâche `pr-reviewer` sur cette tête. Elle ne prouve pas
que la ligne de verdict de ses journaux vient de cette tâche. Les deux premiers moyens ne sont pas essayés
ici (NOT_TESTED), mais rien ne les empêche avec le même UID dans le même pod.

Conditions pour lever `"apply": false` (PR sur chemin réservé, merge de Paul) :

- chaque tâche de revue a son propre pod, sans autre tâche (réglage Optio ou dépôt Optio dédié aux revues),
  prouvé au RUNTIME ;
- ou un environnement de revue sans tâche d'écriture concurrente : pas de worker ni de repair actif dans le
  pod pendant la revue, ce que le publicateur vérifie dans l'API Optio avant de publier.

## Câblage (PR suivantes, chemins réservés)

1. Publicateur : script neuf `scripts/optio/pi-review-publish.sh`, appelé par `dispatch.sh` quand une tâche
   de revue Pi est terminée. Il fait les contrôles de l'étape 2, puis publie la revue avec le jeton de l'App
   relecteur. Il n'est pas écrit ici : il dépend de la signature des enveloppes dans `dispatch.sh` (PR #2235
   en cours, autre agent).
2. Merge : dans `dispatch.sh`, après la revue publiée, lire `pulls/N`, `pulls/N/files`, `pulls/N/reviews`,
   `commits/<tête>/check-runs` et `rules/branches/main`, avec toutes les pages. Puis appeler `pi-merge.sh`
   avec `--head-sha` (tête de l'enveloppe), `--review-task-id` (tâche enregistrée), `--base-sha`
   (`compare/<base>...<tête>`, `merge_base_commit.sha`), `--tree` (`git/trees/<tête>?recursive=1`), `--envelope-sha256` et `--envelope-nonce` (registre
   nonce → tâche du dispatcher), en essai. La sortie porte `apply_allowed` : faux tant que la politique
   porte `"apply": false`. Ajouter `--apply` seulement après la levée de
   `"apply": false`, et pour un dépôt non suspendu par le coupe-circuit. Reporter `"security": true` au
   coupe-circuit.
3. Le merge exige un jeton qui peut merger (Contents en écriture), absent du dispatcher aujourd'hui : jeton
   d'installation de l'App factory, lu par le dispatcher seul.

## Check `factory-review` (PLT-768, actif sur kube-ops)

`scripts/optio/factory-review-publish.mjs` publie le check `factory-review` (PLT-768).
`scripts/optio/factory-review-run.mjs` produit son verdict avec le reviewer Pi, hors PLT-683, dans l'image `factory-optio-pi@sha256:4844736b3ad009bf3aff9f75fb964b8c05e4efe44658ad946f993d2979ff158a` (agent-harness `384c781`, qui contient `70c5301` : effort de raisonnement M4 à `low`, PLT-907). Banc réel : `tests/harness/factory-review-e2e.mjs`.
`success` exige un verdict `factory.review-verdict/v1` `approve` valide pour la tête et la merge-base, une PR sur la
branche par défaut et un relecteur distinct de l'auteur (jamais l'App Factory). Tout le reste donne `failure`.
Le check PR-Agent n'est pas une preuve : la 0.51.0 peut conclure `success` sans verdict du modèle.
Sans `FACTORY_REVIEW_PUBLISH=enabled`, le script ne fait aucun appel.
Le relecteur est MiniMax-M4 (`review/default`, alias de la passerelle), pas le modèle qui écrit le code
(`text/strong`, MiniMax-M3) : la revue reste adverse (PLT-903). L'alias vient de la configuration de la porte
(`FACTORY_REVIEW_MODEL`, `k8s/optional/factory-review/gate-cronjob.yaml`) ; le code n'admet que les deux alias
de la clé `review-gate` et `text/strong` reste son défaut, donc aucun verrou réduit. Le code de la porte est
épinglé (`GATE_COMMIT`) : la ligne n'agit qu'après le déplacement de l'épingle, qui attend la PR du harnais
(agent-harness) admettant l'alias. Retour arrière : retirer la ligne `FACTORY_REVIEW_MODEL` du CronJob de la
porte.

Contexte borné au SHA (PLT-768) : avec `FACTORY_REVIEW_CONTEXT=enabled`, `factory-review-run.mjs` écrit
`pr-context.json` dans le lot, avant le calcul de `FACTORY_BUNDLE_SHA256`. Le producteur est le
`review-context.mjs` de l'image du relecteur (même dossier que `review-job.mjs`). Il ne lit que les objets Git du
clone à la tête et à la merge-base, avec un environnement réduit (aucune clé). Limites de l'image : 40 000 caractères
par fichier, 8 000 par extrait, 150 000 au total ; ce script refuse plus de 200 000 octets, un autre schéma, une autre
tête ou une autre base. Échec fermé : producteur en échec, fichier absent, invalide ou trop gros donnent
`review_context_failed`, `review_context_invalid` ou `review_context_too_large`, sans verdict (le check reste en
échec, jamais une revue sur un contexte partiel). Défaut du code : désactivé (aucune valeur = diff seul).
État (PLT-768) : le contexte reste DÉSACTIVÉ sur la porte ; le CronJob ne porte pas `FACTORY_REVIEW_CONTEXT`.
Cette PR livre le filtre de chemins sensibles (voir ci-dessous) sans rien activer. L'activation vient dans une PR B
distincte, après le merge de celle-ci : elle ajoutera `{name: FACTORY_REVIEW_CONTEXT, value: enabled}` au CronJob, fixera
`GATE_COMMIT` sur le commit de merge de cette PR (le filtre doit exister dans les scripts que la porte récupère, sinon la
porte tournerait avec le contexte et sans filtre) et fera finir `FACTORY_REVIEW_REVISION` par `.1`. Ordre : image du
relecteur (#2748, contient `review-context.mjs`), code du producteur (#2749), filtre (cette PR), activation (PR B, une
seule PR réservée, merge de Paul). L'activation touchera TOUTES les revues de la porte. Retour arrière après activation :
revert de la PR B (ou, dans la même PR, retrait de la ligne `FACTORY_REVIEW_CONTEXT` et de `.1`, avec `GATE_COMMIT`
remis sur l'ancien commit) ; la revue reprend sur le diff seul. Pas de retrait manuel hors Git. À observer après
activation : aucun `review_context_failed`, `review_context_invalid` ni `review_context_too_large` dans les journaux de
la porte. L'assertion `gate-review-context` de `optio-review-manifests-test.sh` attend aujourd'hui l'absence de la
variable ; la PR B la fera attendre `["enabled"]`.

### Contexte et secrets

Ce que le modèle reçoit en plus du diff (code de `review-context.mjs`, agent-harness 384c781, lu le 16/12) :

- les fichiers modifiés (statut `M`) lus en entier à la tête, 40 000 caractères au plus chacun ;
- des extraits (fenêtres de 6 lignes autour de chaque mention) de dix fichiers au plus du dépôt à la tête qui citent un
  fichier modifié, 8 000 caractères au plus chacun, cherchés par `git grep` sur tous les fichiers texte suivis ;
- les noms et conclusions des checks de la tête (non fournis par la porte aujourd'hui : `--checks` n'est pas passé) ;
- 150 000 caractères au total dans le producteur, 200 000 au rendu, 1 Mo pour le lot.

Source : les objets Git du clone fait par la porte, à la tête et à la merge-base exactes ; rien n'est exécuté ni lu hors
du clone. Le contexte ne contient que du contenu Git de la PR : jamais l'environnement du runner, de valeur injectée
par Doppler ni de lecture de secret. Le producteur tourne dans un sous-processus à environnement réduit (`PATH`,
`HOME` temporaire, configuration Git neutralisée), sans clé du modèle ; ses sorties sont ignorées.

Filtre de chemins (`filterContext` dans `factory-review-run.mjs`, après la production du contexte) : un fichier sensible
n'est jamais envoyé, ni en fichier modifié ni en extrait d'un fichier citant. Chacun est ajouté à `omitted` avec son
chemin et la raison `sensible`, jamais son contenu. Le chemin est d'abord normalisé (séparateurs `\` et `/`, casse, `./`,
segments vides), puis jugé en deux temps.

- Chaque dossier du chemin contre : `secrets`, `.ssh`, `.aws`, `.gnupg`, `.kube` (tout le contenu est exclu, code compris).
- Le dernier segment contre : `env` ou `envrc` comme mot du nom, suivi de `.`, `_` ou `-` ou de la fin (`.env`, `.env.*`,
  `.env_local`, `app.env`, `.envrc`, `.env-prod` ; pas `environment.md` ni `envelope.mjs`), `.npmrc`, `.netrc`,
  les extensions `pem`, `key`, `p12`, `pfx`, `tfstate`, `tfvars` suivies de `.` ou de la fin (`server.pem.bak`,
  `terraform.tfstate.backup`, `terraform.tfvars.json`), `kubeconfig` n'importe où dans le nom, `id_rsa*`, `id_ed25519*`,
  `*credentials*`, `*secret*`.

Exception unique : `*secret*` et `*credentials*` sur le dernier segment épargnent un fichier de code évident (`.mjs .cjs
.js .jsx .ts .tsx .py .sh .bash .go .rs .rb .java .kt .c .h .cpp .cs .php` : `secret-scan.mjs`, `secrets.js`, parce que
le nom décrit du code). Elle ne vaut ni pour un dossier ni pour les autres motifs. Échec du filtre (forme inattendue) :
`review_context_filter_failed`, aucun verdict.

Limites : le filtre juge le nom et les dossiers, pas le contenu. Un secret dans un fichier au nom ordinaire reste du
ressort de `gitleaks` (check obligatoire de la PR). Le diff lui-même (`pr.diff`) part déjà au modèle tel quel, y compris
pour un fichier au nom sensible : le filtre ne s'y applique pas.

Journaux : `factory-review-run.mjs` ne sort que des codes de listes fermées (raison, cause, code de sortie, jetons) ;
il n'écrit ni le contexte, ni stderr, ni une valeur d'environnement. Tests (`factory-review-e2e.mjs`) : fichiers
synthétiques, sensibles absents des deux sources et présents dans `omitted`, fichier normal intact, sortie sans valeur
factice ni clé d'API de test.

Ce qui précède : `gitleaks` est un check obligatoire de la PR. Le modèle est servi par Agentgateway, qui le route vers le
fournisseur MiniMax (alias `review/default`) : tout ce qui est envoyé quitte le cluster.

Risque résiduel : un secret déjà commité dans un fichier au nom ordinaire, qui cite un fichier modifié ou qui est
modifié, partirait au fournisseur ; `gitleaks` est la seule protection de contenu.

Canal de confiance : `scripts/optio/factory-review-gate.mjs`, CronJob `factory-review-gate` de
`factory-review-control` (actif, toutes les 5 minutes, dépôt kube-ops seul). Il relit les têtes sans check de l'App, puis publie. Sans verdict, il ne
publie rien : le check absent bloque et le passage suivant réessaie, trois essais par tête et par fenêtre de
6 heures (marque `factory-review-attempt`) ; une panne de modèle ou de budget ne demande donc aucun commit.
Une indisponibilité du fournisseur (`quota_exhausted`, `rate_limited`, `model_server_error`, `gateway_unreachable`)
ne compte pas dans ces essais, relecture d'un refus comprise : le passage ne lance plus d'autre revue et la tête attend
30 minutes (`provider_wait` dans les logs). `model_timeout`, `output_truncated` et les sorties invalides restent des essais.
Aucun jeton de modèle avant la CI : la porte lit les règles effectives de `main` (`rules/branches/main`, sans
permission de plus) et ne relit une tête que si chaque check requis, hors `factory-review*`, y est terminé et vert
(`success`, `neutral`, `skipped`). Sinon elle n'écrit rien sur GitHub, ne consomme ni essai ni place, et note la cause
dans ses logs : `checks_failed`, `checks_pending`, `checks_missing` ou `checks_unreadable` (aucune revue si illisible).
Un workflow hors des règles n'est jamais attendu : pour qu'un check conditionne la revue, l'ajouter aux règles, et
seulement s'il démarre sur toute PR. Une PR factory sur un chemin réservé n'est relue qu'après `pr-scope-check`
vert (approbation de Paul, puis relance du check).
Voie de revue locale (D-2026-12-08-02, `scripts/optio/local-review.mjs`) : **fermée** tant que `LOCAL_REVIEW_KEYS`
est vide. Paul crée la clé (`local-review-sign.mjs keygen`), puis une PR épingle la clé publique et une PR avance
`GATE_COMMIT`. Le relecteur est distinct de l'auteur ; son rapport contient le SHA de tête complet et une ligne
`Verdict : PASS`. Ensuite l'agent du Mac signe depuis son worktree propre avec la copie de `main` (rapport hors du
worktree) : `node ~/Developer/agent/kube-ops/scripts/optio/local-review-sign.mjs sign <PR> --review <rapport>`
(statut `local-review`, `v2.<échéance>.<signature>`). Il refuse un script différent de `origin/main`, une PR « mandat »,
un chemin réservé et un rapport sans ce SHA ou sans ce verdict. Le contrôle du rapport évite une erreur ; il n'arrête
pas un hostile, et l'indépendance du relecteur reste déclarative. La porte publie `success` `local_review_accepted`
sans modèle si la signature vaut pour le dépôt, la PR, la tête, la branche de base et la base de fusion qu'elle
recalcule, avec une échéance non dépassée et à 24 h au plus ; que la PR est prête, d'un auteur humain, sans « mandat »,
sans binaire, avec une base de fusion unique et à jour, dans le périmètre strict de `pr-gate.sh` ; et que tout contrôle
de la tête est vert. Sinon la revue ordinaire s'applique ; une lecture en panne met le passage en erreur. Après
l'échéance, signer à nouveau.

Révocation (le check le plus récent fait foi, les anciens restent) :

- À chaque passage, un `success` local est revérifié pour chaque PR ouverte et prête sur la même tête. Les forks ne
  comptent pas (même tête et même base : même diff ; leur merge reste un geste du propriétaire).
  Il devient `failure` `local_review_stale` si : plus d'attestation en cours de validité (échéance, clé retirée), autre
  PR, branche de base ou base de fusion, PR « mandat », voie worker, chemin réservé, binaire, base de fusion ambiguë ou
  périmée, scripts de la porte différents de `main` (`scope_list_stale`), contrôle de la tête terminé en échec (requis
  ou non ; jamais un contrôle en cours ou absent). Une panne de lecture ne publie rien et met le passage en erreur ;
  l'échéance se juge sans git, donc même si git est en panne.
- Ensuite la PR se re-signe, ou le modèle la relit si aucun de ses verdicts ne l'a déjà jugée. Un refus antérieur du
  modèle continue de bloquer. Une tête partagée par deux PR prêtes exige une attestation par PR.
- Recouvrement : si `main` a modifié, depuis la base de fusion, un fichier que la PR modifie (les deux chemins d'un
  renommage), la porte remplace le `success`, local ou du modèle, par `failure` `base_overlap`, sans revue ni
  acceptation tant que cela dure. Mettre la branche à jour (nouvelle tête). Un `success` du modèle révoqué ne revient
  pas sans nouvelle tête, même si le recouvrement disparaît. Exception : `scripts/check-bash-tests.list` et
  `scripts/check-bash-tests-ci.list`, quand la PR et `main` n'y ont qu'ajouté des lignes. Une PR mergée ou fermée n'est
  pas touchée.
  Le mergeur factory refuse aussi `base_overlap` au moment du merge.

Limites : la révocation attend le passage suivant (5 min ; jusqu'à 30 min si le passage en cours fait des revues), et
ces règles ne valent qu'une fois le commit épinglé avancé (`GATE_COMMIT`, `MERGE_COMMIT`). CronJob arrêté : les
`success` restent. Brouillons, PR fermées, anciennes têtes et PR au-delà des 100 premières ne sont pas revus. Entre
fichiers distincts, un conflit de sens n'est pas détecté : seule l'exigence « branche à jour » (strict, désactivée par
choix du propriétaire le 25/11) le couvre.

Retrait de la clé :

1. Merger une PR qui l'enlève de `LOCAL_REVIEW_KEYS`. La voie se ferme dès le merge (`scope_list_stale`), sans attendre
   `GATE_COMMIT`. La porte révoque les `success` locaux au passage suivant ; vérifier avec 2 et 3.
2. Lister les PR ouvertes qui en portent un :

```sh
gh api graphql --paginate -f query='query($endCursor:String){repository(owner:"SmadjaPaul",name:"kube-ops"){
  pullRequests(states:OPEN,first:50,after:$endCursor){pageInfo{hasNextPage endCursor} nodes{number commits(last:1){nodes{commit{
  checkSuites(first:20,filterBy:{checkName:"factory-review"}){nodes{checkRuns(first:20,filterBy:{checkName:"factory-review",checkType:ALL}){
  nodes{title}}}}}}}}}}}' --jq '.data.repository.pullRequests.nodes[]
  | select(any(.commits.nodes[].commit.checkSuites.nodes[].checkRuns.nodes[]; .title == "factory-review: local_review_accepted")) | .number'
```

3. Repasser chacune en brouillon : `gh pr ready <N> --repo SmadjaPaul/kube-ops --undo`. Avant de la remettre prête,
   pousser un nouveau commit : l'ancienne tête garde son `success`.

Limites : la liste ne voit que la dernière tête des PR ouvertes, et un détenteur du jeton GitHub peut annuler le
brouillon. En cas de vol de la clé, ne merger plus rien et examiner aussi les PR fermées et les anciennes têtes.

Un refus porte ses constats dans `output.text` du check (dix au plus, 6 000 caractères) : texte de modèle **non
vérifié**, neutralisé et caviardé (`findingsText`) ; jamais le résumé du modèle, sa réponse brute ni stderr.
`failure` vient d'un verdict autre qu'`approve`, d'un binaire ou d'une lecture GitHub en panne pendant la publication.
Elle se corrige par un commit, ou se relit sur le même SHA dans deux cas : le relecteur a changé
(`FACTORY_REVIEW_REVISION`, posée par une PR mergée), ou un faux positif est établi et déclaré par une PR qui ajoute
`{"pr": N, "head": SHA, "reason": "...", "evidence": "..."}` à `scripts/optio/review-rechecks.json`
(chemin réservé, lu sur `main`, une revue par entrée ; une entrée ne se retire pas). Chaque verdict est un nouveau check, les anciens restent.
Bornes : trois verdicts du modèle par SHA, trois essais par relecture, jamais de relecture d'un `success` du modèle (il
ne se révoque que par `base_overlap`), jamais de `success` sans verdict `approve` ou attestation locale. File : trois revues par passage, la tête qui attend depuis le plus longtemps d'abord. CronJob en panne : aucun check, donc toutes les PR bloquées une fois
le ruleset appliqué ; retour arrière : `suspended = ["kube-ops"]` (homelab-infra `terraform/github`), apply, corriger, retirer. Les PR de forks ne sont pas relues. La clé de l'App et la clé Agentgateway
restent dans ce namespace (Secret `factory-review-gate-app` : `app-id`, `private-key.pem`).

État au 07/12 : CronJob actif et ruleset 28969374 appliqué sur kube-ops (checks requis, contournement :
rôle admin en mode `pull_request`). Réactivation depuis zéro : Secret, `suspend: false`, un check observé,
puis le ruleset ; jamais l'inverse (il bloquerait toutes les PR). Arrêt : désactiver le ruleset, puis
`suspend: true`.

Depuis agent-harness#220, le reviewer `text/strong` appelle le modèle sans raisonnement étendu : avec
raisonnement, des revues remplissaient la sortie sans verdict (`reviewer_failed`). Retour arrière de cette
image : digest `sha256:5d16145f7b17aec481535f7f934a06b230044da49250866e9094e16041e30fde` (agent-harness
`8f951d5`), dans `gate-cronjob.yaml`, ce document et `tests/harness/optio-review-manifests-test.sh`.
