# Mergeur déterministe des PR factory (PLT-694)

État : **`enabled`, tout chemin non réservé** (17/12/2026, mode autonome décidé par Paul ; avant : `docs/architecture/` seul) (décision de Paul, homelab-infra D-2026-12-08-05), mergeur épinglé sur `38e963f4` (#2960, commentaires sur le diff et PR de l'agent du Mac ; avant : `40573b29`, #2926, liste réservée d'agent-harness ; `aba2e032`, #2931, chemins réservés de homelab-infra et garde-fous de l'improver ; `a8ece6fd`, #2783, 7 dépôts de plus : l'App est installée sur les 8 dépôts le 18/12/2026), porte sur `38e963f4`.
Extension aux autres dépôts (18/12/2026, décision de Paul, sans les durcissements reportés à PLT-921) : registre activé
pour agent-harness, website, homelab-infra, mes-mots, ha-config et les deux providers ; Atlas refusé (aucun check).
Effective après l'épinglage de `MERGE_COMMIT` (PR séparée) et l'installation de l'App sur chaque dépôt ; d'ici là
chaque dépôt sans App journalise `app_not_installed` (section « Extension aux autres dépôts »).
Preuves 1 à 4 et 6 (kube-ops#2546) : PASS ; preuve 5 (revert) : NOT_PROVEN ; revert manuel d'un document et script de revert répétés en simulation, STATIC (PLT-694).

`scripts/optio/factory-merge.mjs`, `factory-merge-decide.mjs`, `factory-merge-git.mjs`, registre `factory-merge-policy.json` (PLT-639), CronJob `factory-merge` (`factory-review-control`), App `smadja-factory-merger`
(6107916), Secret `factory-merge-app`. `pi-merge.sh` reste désactivé : ne pas le réactiver.

## Qui merge quoi

Règle : homelab-infra `docs/decisions.md`, D-2026-12-08-03. La voie `--admin` n'est ouverte que si cette entrée est
sur son `main`.

| Acteur | Merge |
|---|---|
| Worker Optio, reviewer | jamais |
| Mergeur `smadja-factory-merger` | son périmètre (ci-dessous), selon son état |
| Agent admin du Mac lancé par Paul, sous mandat administratif (D-2026-12-07-06) | après revue indépendante et checks verts (procédure ci-dessous) |
| Paul | `MANDAT`, changement des règles de merge, exceptions de sécurité, chemins réservés (sauf l'exception de la procédure) |

Procédure de l'agent du Mac. `--admin` sert au seul verrou `update`, mais il franchit aussi `factory-review` : le
rôle admin peut contourner ce ruleset, seule la lecture ci-dessous protège ce check.

```bash
R=SmadjaPaul/kube-ops N=<numéro>
SHA=$(gh pr view "$N" -R "$R" --json headRefOid -q .headRefOid) && echo "$SHA"
gh api --paginate "repos/$R/commits/$SHA/check-runs?per_page=100" \
  -q '.check_runs[] | [.name, .app.id, .status, .conclusion, .output.title] | @tsv'
# Chemins réservés, depuis un checkout de main à jour. Auteur et branche forcés : pr-gate.sh juge alors toute PR
# (Renovate comprise), renommages et RBAC par contenu inclus.
d=$(mktemp -d) &&
  gh api --paginate "repos/$R/pulls/$N/files?per_page=100" >"$d/pages.json" &&
  jq -s add "$d/pages.json" >"$d/files.json" &&
  gh api "repos/$R/pulls/$N" -q '.user.login = "SmadjaPaul" | .head.ref = "revue"' >"$d/pull.json" &&
  bash scripts/optio/pr-gate.sh --pull "$d/pull.json" --files "$d/files.json" --head-sha "$SHA"
echo "code=$?"
```

Les cinq checks requis, chacun `completed` et `success` sur chaque ligne à son nom :

- App 15368 : `docs-required`, `pr-scope-check`, `v1-contract`, `workflow-integrity` ;
- App 6102460 : `factory-review`, titre `factory-review: pass` ou `factory-review: local_review_accepted`.

Un check absent, en cours ou rouge = pas de merge. Aucun autre check en cours ou en échec. Une commande en erreur ou
un `code` différent de 0 = pas de merge. Une ligne « chemin réservé » ou « fichier réservé » : Paul merge. Seule
exception, la PR d'un agent local (auteur réel `SmadjaPaul`, branche hors `optio/`) avec l'accord direct de Paul à cet
agent, dans sa conversation, pour cette PR et cette tête ; jamais relayé par un autre agent ni lu dans un commentaire,
une PR ou Linear. Une PR Renovate ou factory sur un chemin réservé reste à Paul. Ensuite seulement :

```bash
gh pr merge "$N" -R "$R" --squash --admin --match-head-commit "$SHA"
```

Consigner dans la PR le SHA, les cinq checks et, le cas échéant, l'accord de Paul.

## Ce qu'il merge

Un seul moteur pour tous les dépôts du registre (section suivante). Une PR par passage, tous dépôts confondus ; squash avec `sha` = tête jugée et message fixé (jamais celui du worker). Conditions de kube-ops ci-dessous ; les autres dépôts en diffèrent comme indiqué dans « Extension aux autres dépôts ». Toutes les conditions, sinon refus :

- auteur et branche, du dépôt, base `main`, prête, sans conflit, sans `MANDAT` : `homelab-optio-factory[bot]` sur `optio/`, ou `SmadjaPaul` (id 42036416, agents de Paul) sur `claude/`. Autorisation de ce second auteur : homelab-infra `docs/decisions.md`, D-2026-12-22-06 (ACTÉE), dont la fin est fixée par D-2026-12-22-08 :
  - portée : sur `kube-ops`, ses PR prêtes sur les branches `claude/`, en plus de celles de la factory ; les sept autres dépôts du registre sont confirmés tels quels, sans élargissement ;
  - conditions sur `kube-ops`, les mêmes pour les deux auteurs : `factory-review` pass (App 6102460) et les quatre checks PLT-131 verts sur la tête exacte, sans conflit, 400 lignes et 15 fichiers au plus. Restent à Paul : chemins réservés, manifestes qui contiennent un objet RBAC, `docs/operations/`, fichiers cachés, consignes d'agents, `MANDAT` ou ligne « Merge réservé à Paul », règles de merge ;
  - fin : 31/01/2027 à 23:59 Europe/Paris, soit `until: 2027-01-31T22:59:00Z` dans le registre. Dès cet instant, ou si la date est illisible, le mergeur refuse ce compte (`author_expired`) dans les huit dépôts, date relue juste avant l'écriture du merge ; Optio n'est pas concerné ;
  - retrait : une PR `kube-ops` retire ensuite `SmadjaPaul` du registre, pour les huit dépôts (PLT-1078). Effet et retour arrière sur `kube-ops` : par `MERGE_COMMIT`, dans une PR séparée ;
- retenue : une PR d'agent prête est candidate au merge. La garder en brouillon jusqu'au GO de sa relecture, ou réserver le merge à Paul dans son titre, sa description, un commentaire (sur le diff aussi) ou une revue : ligne « Merge réservé à Paul : <raison> » (forme officielle, en début de ligne ; variantes acceptées, dont « Fusion réservée à Paul »), `MANDAT`, « ne pas merger », « ne pas fusionner » ou « do not merge ». Les autres formulations ne sont pas toutes reconnues : le brouillon reste la règle. Un texte retient, il ne libère jamais : le retirer lève la retenue. D'un compte humain, tout `MANDAT` retient, même « aucun MANDAT » ; d'un bot, dans un commentaire ou une revue, seuls « MANDAT requis » et une ligne qui commence par `MANDAT` ; dans la description de sa PR, tout `MANDAT` sauf une ligne ou une cellule qui dit seulement « aucun MANDAT » ou « aucun MANDAT requis » ; dans un titre, tout `MANDAT` ;
- historique linéaire : un commit de `main..tête` à plusieurs parents = refus (un commit de merge fabriqué annule
  du contenu de `main` sans le montrer) ; « Update branch » en crée un : ouvrir une PR neuve ;
- fichiers jugés = résultat réel du merge, calculé dans le pod : `git merge-tree --write-tree <main> <tête>` puis
  diff avec `main` (chemins, modes, tailles ; un renommage compte comme suppression et ajout ; conflit ou binaire =
  refus). Ni `pulls/N/files`, ni le commit de test de GitHub, périmé dès que `main` avance ;
- modes (`file_mode`) : `100644`, ou `100755` seulement si le fichier l'était déjà dans `main` (PLT-919, 18/12/2026 :
  modifier un script exécutable existant). Refus : nouveau fichier exécutable, `100644` rendu exécutable, lien
  symbolique, sous-module, renommage d'un exécutable (compte comme ajout). Limite : le contenu de ces scripts reste
  dans le mandat (chemins non réservés de `pr-scope-check.sh`), qui seul borne ce que le worker peut faire exécuter ;
- ce calcul : dépôt nu neuf sous `/tmp`, sans gabarit ni hook, lecture anonyme, aucune configuration système ou
  utilisateur (un `.gitattributes` de la PR ne peut donc nommer aucun programme). Git >= 2.38 exigé : l'image
  (Ubuntu 24.04) porte 2.43, lu dans le Dockerfile amont, NOT_TESTED dans le pod ; plus ancien = refus ;
- retard sur `main` toléré (décision de Paul, 18/12/2026) : plus de refus `base_overlap` ; seul un conflit réel
  (`merge_conflict`) bloque. Les contrôles ont tourné sans les changements de `main` : un résultat qui compile mal
  sans conflit textuel est un risque accepté, à corriger après coup ;
- base jamais changée (timeline) : sinon les checks exigés n'ont pas tourné contre `main` ;
- aucune demande de changement sur une autre PR, ouverte ou fermée, portant la même tête (recherche GitHub) ;
- mandat (élargi le 17/12/2026, décision de Paul, mode autonome) : tout chemin non réservé, hors fichiers cachés, `MANDAT`, `AGENTS.md`, `CLAUDE.md` et documents qu'ils citent ;
  `pr-gate.sh --strict` du commit épinglé (400 lignes, 15 fichiers, sans exclusion ni justification, chemins réservés,
  RBAC par contenu), jugé sur le merge réel et de la même façon pour chaque auteur : un manifeste qui contient un objet RBAC est réservé, même si
  la PR n'en change pas cette partie. `docs/operations/` est exclu : des agents admins y suivent des commandes.
  Élargir ce mandat demande une PR relue ;
- contrat de `pr-gate.sh --strict` lu par le mergeur ; preuve : test « contrat de pr-gate.sh --strict » de `tests/harness/factory-merge-decide.mjs`, qui appelle le vrai script, et cas nommés de `tests/harness/optio-pr-gate-test.sh` :
  - entrées : `--pull` (auteur et branche fixés à `factory-merge` et `optio/factory-merge`, sans description ni revue) et `--files` (`filename`, `additions`, `deletions`, `patch` de chaque fichier du merge réel) ;
  - code 0, admise : 400 lignes et 15 fichiers au plus, aucun fichier réservé. Seul ce code admet ;
  - code 1, refusée : 401 lignes ou 16 fichiers, documentation comprise (`factory-docs-strict`), même avec « Taille justifiée » (`factory-big-justified-strict`) ; chemin réservé ;
  - code 1, RBAC par contenu : manifeste `.yaml`, `.yml` ou `.json` (casse ignorée : `rbac-upper-ext`, `rbac-mixed-ext`) dont le `patch` contient un `Role`, `ClusterRole`, `RoleBinding` ou `ClusterRoleBinding`, ou dont le `patch` est absent ou nul (le mergeur l'omet quand il dépasse un million de lignes : le fichier est alors réservé) ; kustomization qui ajoute une ressource distante ou un fichier ni YAML ni JSON (`kustomize-*`) ;
  - code 2, entrée invalide : JSON illisible, liste vide, fichier absent, option inconnue ;
- garde-fou de l'improver (PLT-982) : une PR qui modifie une skill et un test ou une éval dans le même diff est
  refusée (`skill_and_test`). Un chemin réservé l'est aussi (`out_of_scope`, `path_outside_mandate`) : son merge
  reste à Paul ;
- `factory-review` : dernière exécution de l'App 6102460 sur la tête exacte, `success`, titre `factory-review: pass` ;
- les quatre checks de PLT-131 et tout check requis au vert dans **chaque** suite de la tête (une relance dans sa
  suite remplace) ; aucun check en cours ou en échec. Un run rouge ou annulé d'une autre suite : nouveau commit ;
- aucune demande de changement ; seul un humain peut en écarter une (écartée par un bot : bloque) ; base à jour si une règle l'exige (aujourd'hui : non) ;
- protections vues par son propre jeton : verrou `update` présent et isolé, contournable par lui en mode
  `pull_request` ; **tout autre ruleset `current_user_can_bypass: never`** ; sinon il ne merge rien ;
- permissions de l'App inchangées. Seconde lecture complète, puis PR (base, SHA, tête, titre, description), revues, chronologie,
  commentaires sur le diff, checks et `main` relus avant le merge : tout écart refuse (`changed_before_merge`).

## Garde-fous de l'improver (PLT-982)

Ce moteur ne merge une PR de la boucle d'amélioration (`/harness-improve`) que si elle ne touche aucun chemin
réservé. La liste exacte est `RESERVED_PATHS` de `scripts/optio/pr-scope-check.sh` pour kube-ops et `reserved` de
`scripts/optio/factory-merge-policy.json` pour les autres dépôts. Les branches `skillopt/` ne passent pas par ce moteur : leur préfixe n'est pas
dans le registre.

Une PR qui modifie une skill et un test ou une éval (`tests/`, `test/`, `evals/`, `agents/eval/`, `*.test.*`) dans
le même diff est aussi refusée (`skill_and_test`).

Limites :

- la règle juge une PR à la fois : deux PR successives relèvent de la revue ;
- `skill_and_test` ne reconnaît une skill que sous un dossier `skills/` ;
- `tests/harness/optio-pr-gate-test.sh` suit la revue ordinaire (PLT-609, décision de Paul du 02/12/2026) ;
- `metrics/` d'agent-harness n'est pas réservé : des passages automatiques y écrivent leurs mesures ;
- la revue contradictoire ci-dessous est une règle, aucun contrôle ne la vérifie.

La liste `reserved` d'agent-harness est volontairement plus large que `policy.yml` de ce dépôt : ce moteur merge sans
humain, alors que `policy.yml` suit le verrou étroit de PLT-609. `scripts/verify_adoption.py`, par exemple, est réservé
ici depuis PLT-982 et libre là-bas. Tout chemin réservé là-bas doit l'être ici. Ces règles prennent effet quand `MERGE_COMMIT`
(`k8s/optional/factory-review/merge-cronjob.yaml`) avance sur un commit qui les porte.

Avant le merge de Paul d'une PR qui touche un garde-fou, une revue contradictoire est exigée : un relecteur
autre que l'auteur relit le diff avec pour but de montrer comment il affaiblit le garde-fou, et écrit sa
conclusion dans la PR. Sans cette revue, Paul ne merge pas.

## Registre des politiques (PLT-639)

Le moteur est unique ; chaque dépôt a une politique en données dans `scripts/optio/factory-merge-policy.json`. Aucune
constante de dépôt dans le code. Un dépôt absent du registre ou `enabled: false` est refusé (`repo_not_qualified`)
sans aucun appel à GitHub.

| Champ | Sens |
|---|---|
| `repo`, `base`, `prefix` | dépôt, branche de base, préfixe des branches du worker |
| `worker` | login et id de l'auteur admis |
| `workers` | à la place de `worker` + `prefix` : auteurs admis, chacun `login`, `id`, `prefix` (finissant par `/`) ; la branche doit porter le préfixe de SON auteur |
| `protection` | `rulesets` (défaut : verrou `update` et rulesets lus, voir plus bas) ou `none` (rien n'est lu, plancher seul) |
| `review` | `factory-review` (défaut : check de la porte exigé, titre `factory-review: pass`) ou `none` (la porte ne juge pas ce dépôt ; `factory-review` interdit dans `checks`) |
| `checks` | plancher non vide : contexte vers id de l'App ; exigé même si un ruleset est affaibli |
| `paths` | jugement des chemins (ci-dessous) |
| `enabled`, `reason` | admission ; `reason` obligatoire en pratique pour un refus par défaut |

`protection: none` et `review: none` ne sont jamais implicites : une entrée sans `factory-review` ni `review: "none"`
est refusée (`policy_invalid`).

Jugement des chemins, `paths.mode` :

- `kube-ops-scope` : règles de ce dépôt (consignes d'agents, `pr-gate.sh`) ; réservé à kube-ops ;
- `reserved-list` : `reserved` (liste, vide permise : le socle reste), `maxFiles`, `maxLines`. Une entrée, avec ou sans « / » final, protège le
  fichier ET le répertoire de ce nom (`infra` interdit `infra` et `infra/main.tf` ; `tofu/` interdit `tofu` et `tofu/x`).
  Joker repris des listes existantes (comparateur écrit à la main, sans expression régulière construite) : `*` reste dans un segment, `**` (segment entier) couvre zéro ou plusieurs segments (`plugins/*/hooks/`, `renovate.json*`, `**/package.json`) ; une
  entrée faite seulement de `/` et `*` est refusée.
  Socle réservé obligatoire, que le registre ne peut pas retirer : `CODEOWNERS` (racine, `.github/`, `docs/`), `.github/`,
  `scripts/optio/factory-merge*`, `AGENTS*`, `CLAUDE*`, `docs/decisions*`. Sont aussi refusés les chemins non ASCII,
  cachés et `MANDAT`. Liste vide ou mode inconnu : le registre est refusé (`policy_invalid`) ou le chemin est refusé.
  Les identifiants (App, worker, checks) sont des entiers strictement positifs, sinon `policy_invalid`.

Par passage : pour chaque dépôt activé, installation de l'App du dépôt (`/repos/{repo}/installation` ; 404 =
`app_not_installed`, sans écriture, ligne journalisée et sortie non nulle), mêmes permissions exactes, jeton limité à ce
dépôt, `main` et URL de clone du dépôt. Une erreur fatale d'un dépôt (dont une permission élargie,
`merger_permissions_refused`) est journalisée en ligne `error` ; les autres dépôts continuent, les lignes déjà produites
sont conservées et la sortie est non nulle. Après toute tentative de PUT de merge (réussie, en erreur ou en délai), le
passage s'arrête : jamais deux PUT. `FACTORY_MERGE_REPOS` (liste
séparée par des virgules) restreint les dépôts demandés ; un dépôt demandé non qualifié est journalisé.

Lecture du merge réel (`git merge-tree`) : anonyme pour un dépôt public ; pour un dépôt privé (champ `private` de la
PR lue par l'API, pas le registre), jeton d'installation du passage, limité à ce dépôt, passé à git par l'environnement
(`GIT_CONFIG_*` : en-tête limité à `https://github.com/`, sans redirection ni assistant d'identifiants), jamais en
argument ni dans la trace ; un échec ne rend que `git_failed`. En mode `enabled` ce jeton a aussi l'écriture : git ne
fait que `fetch`.

Admission d'un dépôt d'origine (avant le 18/12/2026), une PR relue par dépôt (le fichier est réservé : Paul merge) :

1. App `smadja-factory-merger` installée sur ce seul dépôt, mêmes permissions exactes ; rulesets vérifiés
   (verrou `update` isolé, `pull_request`, `non_fast_forward`, checks du plancher).
2. Entrée complète : worker réel, plancher de checks réellement exigé par le ruleset, `paths`, `enabled: true`.
3. Revue contradictoire de la politique, puis `dry-run` : refus attendus sur chemin réservé, check absent, mauvais
   auteur. Preuve consignée dans le ticket.
4. Un dépôt qualifié par ailleurs (ex. Pi admis) reste refusé tant que ces étapes ne sont pas faites.

## Extension aux autres dépôts (PLT-639, 18/12/2026)

Décision de Paul : étendre tout de suite le merge autonome, sans attendre les durcissements (PLT-921). Remplace, pour
ces dépôts, les étapes 1 (rulesets) et 3 (`dry-run` préalable) ci-dessus. Garde-fous gardés : plancher de checks verts à
la tête jugée, chemins réservés du dépôt et socle, une PR par passage, trace JSON et trailers `Merged-By-Agent`.

| Dépôt | Visibilité | Plancher `checks` (App 15368) | Chemins réservés (en plus du socle) |
|---|---|---|---|
| agent-harness | privé | `validate`, `gitleaks`, `semgrep`, `osv-scanner`, `harness-score`, `policy-check` | liste de `policy.yml` ; `policy-check` rouge (approbation de Paul absente) = refus |
| website | privé | `validate` | `apps/partner/`, `apps/partner-studio/`, `design-systems/partner/`, `content/partner/` (AGENTS.md : changement visuel Partner = accord de Maureen) |
| homelab-infra | privé | `Markdown links and hygiene` | `.github/`, `scripts/`, `terraform/`, `tools/`, `mise.*` (PLT-1039 : outillage, CI et IaC = Paul) |
| mes-mots | privé | `check`, `browser`, `scan` | `CODEOWNERS` étendu aux occurrences imbriquées : `**/wrangler.jsonc`, `**/wrangler.toml`, `**/package.json`, `**/package-lock.json` |
| ha-config | privé | `yamllint`, `shell-and-bootstrap`, `check-config (2026.11.2)`, `template-tests (2026.11.2)` | aucun (socle) ; renommer ces deux checks à chaque montée de HA |
| terraform-provider-polyfin | public | `provider-go-tests`, `workflow-integrity` | aucun (socle) |
| terraform-provider-aiostreams | public | `provider-go-tests`, `workflow-integrity` | aucun (socle) ; protection classique stricte : une PR en retard est `not_mergeable` |
| Atlas | privé | aucun check (CI suspendue) | refusé (`repo_not_qualified`) jusqu'à la reprise de la CI |

Différences avec kube-ops : `protection: none`, `review: none` ; `maxFiles` 100, `maxLines` 4000. Tout autre check de la tête doit aussi être
terminé et vert (`check_failed_or_pending`), y compris les checks conditionnels (chemins).

Prérequis par dépôt, hors code : App `smadja-factory-merger` (6107916) installée avec ses permissions exactes
(Contents et Pull requests en écriture, Checks et Metadata en lecture). Sans elle : `app_not_installed`, sortie non nulle
du Job. Puis la PR de pin de `MERGE_COMMIT`.

### Perte de garantie sans verrou `update`

Un dépôt privé d'un compte gratuit n'a ni ruleset ni protection de branche (l'API répond 403) ; les deux providers
publics n'ont pas de ruleset. Conséquences, acceptées par Paul :

- aucun verrou atomique : entre la dernière lecture et le PUT, seul `sha` (tête attendue) protège ; `main` peut avancer
  (risque déjà accepté de la base en retard) ;
- GitHub n'exige aucun check au merge : seul le plancher du registre, lu par le mergeur, le fait. Un check conditionnel
  pas encore créé au moment de la lecture n'est pas vu ;
- le worker, l'App Optio et Paul peuvent aussi merger ou pousser sur `main` sans passer par le mergeur : le mergeur
  n'est pas une barrière, il est la voie autonome. Les durcissements (rulesets payants, verrou, Pro) : PLT-921.

## Trace d'un merge

Une ligne JSON par décision, sur la sortie du Job : `repo`, `pr`, `head`, `merge_sha` (renvoyé par l'API de merge),
`worker`, `branch`, `ticket` (motif `PLT-\d+|PRD-\d+` dans la branche, sinon le titre ; sinon `null`), `decision`,
`reasons`, `ts`. Après un merge, `post_merge` : la PR est relue (`merged: true`, `merge_commit_sha` égal à
`merge_sha`), `PASS` ou `FAIL` (code de sortie 1 si `FAIL`).

Le message de merge est fixé et porte les mêmes champs en trailers : `Merged-By-Agent: factory-merge`, `Worker`,
`PR: <dépôt>#<n>`, `Head: <sha>`, `Ticket` si trouvé. Le texte du worker n'y entre jamais ; le ticket n'est repris que
s'il correspond au motif. Ceci relie ticket, agent, PR et commit ; le job Optio se relie par l'horodatage et la PR.

## Configuration des rulesets (remplace homelab-infra#925)

| Ruleset | Règles | Contournement |
|---|---|---|
| 27341423 (PLT-131) | PR, 4 checks Actions | aucun (inchangé) |
| 28969374 (PLT-768) | PR, `factory-review` App 6102460 | rôle admin, `pull_request` (inchangé) |
| nouveau (PLT-694) | `update` **seul** | rôle admin (5), App 6107916, App `kube-ops-revert-bot` (5854711) ; `pull_request` |

Le contournement vaut par ruleset : le mergeur et le revert bot passent le verrou, jamais les checks. Le worker,
sans contournement, ne peut plus merger ni écrire sur `main`. homelab-infra#925 doit devenir :

```hcl
bypass_actors {
  actor_id    = 5 # rôle admin
  actor_type  = "RepositoryRole"
  bypass_mode = "pull_request"
}
bypass_actors {
  actor_id    = 6107916 # smadja-factory-merger
  actor_type  = "Integration"
  bypass_mode = "pull_request"
}
bypass_actors {
  actor_id    = 5854711 # kube-ops-revert-bot
  actor_type  = "Integration"
  bypass_mode = "pull_request"
}
rules {
  update = true
}
```

Nom et description à corriger (« admin » seul est faux). Plan attendu : 1 création.

## Avant le verrou : fermer les voies détournées

1. `REVERT_BOT_PRIVATE_KEY` est un secret de dépôt : un workflow poussé sur une branche peut le lire, et
   `homelab-optio-factory` a Workflows en écriture. Le placer dans un environnement limité à `main`
   (`environment:` sur les deux jobs `revert` et `merge-revert` de `post-merge-verify.yaml`, qui lisent la clé),
   puis supprimer le secret de dépôt.
2. Retirer Workflows à l'App `homelab-optio-factory`.
3. Confirmer que `ARC_DRIFT_TOKEN` (secret de dépôt) n'a que la lecture.
4. Revert bot : **jamais d'auto-merge** avec le contournement `update` (branche au nom prévisible : un autre commit
   passerait). Merger #2510 avant le verrou : merge direct avec `sha` = commit poussé par le bot.

## Preuves réelles avant activation

PR jetables, jamais mergées. Consigner le résultat dans PLT-694.

1. Après apply : `gh api repos/SmadjaPaul/kube-ops/rulesets/<id>` pour les trois rulesets (acteurs du tableau).
2. Worker (jeton d'une tâche Optio) sur une PR verte et approuvée : merge API refusé, `gh pr merge --auto` sans
   effet, `git push origin HEAD:main` refusé.
3. Mergeur : PR jetable « SONDE PLT-694 … » prête, sans conflit, qui **ajoute un fichier binaire**. Attendre les
   quatre checks verts et `factory-review` en échec (binaire : jamais de verdict favorable ensuite). Puis un Job tiré
   du CronJob avec `node /work/kube-ops/scripts/optio/factory-merge-probe.mjs <numéro>` (`MERGE_COMMIT` épinglé).
   Attendu : `"result":"PASS"`, merge et écriture sur `main` refusés par une règle nommée (403, 404 ou 422 sans
   règle : FAIL). Fermer la PR.
4. `dry-run` (jeton en lecture) : avant le verrou, `merge_lock_missing` ; après, aucun `merger_can_bypass` ;
   `refuse` sur une PR avec demande de changement, hors `docs/`, ou sans verdict ; `would_merge` sur une PR saine.
5. Revert bot : un revert de répétition est mergé par `merge-revert` à travers le verrou.
6. Positif : première PR docs d'Optio mergée par `smadja-factory-merger[bot]`, `merged_by` relevé.

## Revenir sur une livraison du mergeur

Aucun revert automatique : `post-merge-verify.yaml` ne se déclenche que sur `k8s/applications/**` (décision `NONE`
pour un document). Procédure, dans un worktree neuf depuis `origin/main` :

```bash
C=<commit du mergeur sur main>   # squash, un seul parent
git revert --no-edit "$C"
git diff "$C^" HEAD -- $(git diff --no-renames --name-only "$C^" "$C")   # attendu : vide
npm run check:documentation && node scripts/check-documentation-integrity.mjs --changed-from origin/main
```

Puis une PR ordinaire. Un conflit, ou un diff non vide : `main` a changé ces fichiers depuis ; corriger à la main.
Un revert ouvert par un agent (`claude/`) ou un worker Optio (`optio/`) est une PR comme une autre : le mergeur peut le
merger si toutes ses conditions sont réunies. Un revert du mergeur touche des chemins réservés : il suit « Qui merge quoi ». Si la
cause est le mergeur lui-même, poser d'abord `suspend: true`.

Qualification du 08/12 sur `8250b211` (#2546), clone jetable, sans écriture GitHub : arbre identique à `8250b211^`
pour le fichier, décision du mergeur rejouée, `post-merge-revert.sh` répété avec un faux `gh` (STATIC). Pour la
preuve 5 en réel reste le passage du verrou par `kube-ops-revert-bot` : NOT_PROVEN. Son revert attend aussi un
`factory-review` favorable ; après environ 45 minutes sans merge, `merge-revert` échoue et alerte.

## Activation et arrêt

Une PR par étape, merge par Paul (`k8s/optional/factory-review/` est réservé) :

1. `MERGE_COMMIT` = commit de `main` qui porte le script, `FACTORY_MERGE: dry-run`, `suspend: false`.
2. Après les preuves 1 à 4 : `FACTORY_MERGE: enabled`, documentation seule (D-2026-12-08-05, qui permet d'activer sans la preuve 5). La preuve 5 (revert, par simulation
   représentative ou environnement isolé, sans panne provoquée) précède tout élargissement aux manifests.

Arrêt : `suspend: true`. Retour complet : désactiver aussi le ruleset `update` (le worker pourra de nouveau merger
une PR verte et approuvée). Journal : une ligne JSON par PR (section « Trace d'un merge »).

## Risque accepté (M1)

Les trailers du message de merge (`Merged-By-Agent`, `Worker`, `PR`, `Head`, `Ticket`) sont voulus : ils tracent le
merge. Branche, worker et titre servent à refuser (jamais à élargir) ; ils n'entrent pas dans le message, qui ne reprend
que le motif de ticket.
