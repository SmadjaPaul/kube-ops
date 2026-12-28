# Optio : orchestrateur sans LLM (PLT-527)

Le travail planifié décrit dans [optio-intake.md](optio-intake.md) devient un script déterministe,
`scripts/optio/dispatch.sh`. Les règles du passage — quels tickets, quelles revues, quelles corrections,
quelles reprises — ne dépendent plus d'un modèle : elles sont écrites en bash et en jq, et testées hors
réseau. Le modèle n'intervient que dans le travail de code et dans les reprises de PR d'autres dépôts.
PLT-915 : pour kube-ops, le dispatch ne crée plus de `[REVUE PR-N …]`, de `[CORRIGE PR-N k]` ni de
`[REPRISE …]`, et ne pose ni avis « geste humain » ni `Needs-operator` pour une PR ouverte : la porte
`factory-review` relit, `factory-merge` merge, et la reprise native d'Optio (`autoResume`) corrige une PR
rouge ou en conflit. Les sections ci-dessous sur les revues et corrections du dépôt principal décrivent
l'ancien comportement, retiré par PLT-915 : lecture historique seulement.

## Mode essai par défaut

Sans `--apply`, le script **n'écrit rien** : ni dans Optio, ni dans Linear. Il affiche seulement les actions
prévues.

```bash
bash scripts/optio/dispatch.sh             # essai : aucune écriture
bash scripts/optio/dispatch.sh --apply     # exécution
```

## Entrées

| Élément | Origine | Rôle |
|---|---|---|
| `LINEAR_INTAKE_KEY` (`LINEAR_API_KEY` acceptée en repli) | secret privé, écrit par `optio-secret-sync` | en-tête `Authorization` de la requête Linear |
| `OPTIO_API_TOKEN` | secret privé | en-tête `Authorization: Bearer` de l'API Optio |
| `OPTIO_API_URL` | variable du travail | base de l'API Optio (défaut `http://optio-api.optio.svc.cluster.local:4000`) ; seuls ce service et `http://127.0.0.1:<port>` (ou `localhost`) sont admis, sinon code 2 avant tout appel |
| `OPTIO_WORKSPACE_ID` | variable du travail | en-tête `x-workspace-id` |
| `OPTIO_DISPATCH_LOCK_FILE` | variable du travail | fichier de verrou local (défaut `$TMPDIR/optio-dispatch.lock`) |

Options : `--apply`, `--slots N` (places d’agent, 3 par défaut), `--instructions FILE`,
`--select-actions FILE`, `--api-url URL`, `--repo-url URL`, `--pi-release FILE`.

Les secrets ne passent jamais en argument : ils sont écrits dans un fichier d'en-têtes en mode 600, lu par
curl avec `-H @fichier`. Le test vérifie qu'aucune valeur de secret n'apparaît ni dans la sortie ni dans la
ligne de commande, et que les trois en-têtes sont bien présents.

## Dépôts (PLT-542)

Un ticket est éligible avec une ligne exacte `Dépôt: <nom>` ; noms admis (liste `ALLOWED_REPOS` du sélecteur) :
kube-ops, agent-harness, website, homelab-infra, Atlas, ha-config, terraform-provider-polyfin,
terraform-provider-aiostreams. Deux dépôts différents dans un ticket l'écartent. La tâche n'est créée que si le
dépôt figure dans `GET /api/repos` (`{"repos":[{"repoUrl":…}]}`), sous le même propriétaire que `--repo-url` ;
si cette liste est illisible, aucun ticket n'est pris et l'erreur est comptée. Une seule exclusion par le
texte (décision de Paul du 30/11) : le ticket cite Proxmox ou Talos et aussi un apply, OpenTofu ou Terraform ; les adresses http(s) et les jetons `outil@version` (`terraform@1.17.3`) sont retirés avant la recherche (PLT-639). Un
chemin réservé n'écarte pas le ticket : le merge de sa PR est réservé à Paul, contrôlé par `pr-scope-check`.

### Rejet visible dans Linear (PLT-542)

Un ticket `wip:optio` écarté pour une zone interdite, une ligne `Dépôt:` absente, ambiguë ou non admise reçoit
UN commentaire Linear : `optio-dispatch, écarté : <règle> (<motif>)`. Le motif est le terme de la liste des zones
ou le nom du dépôt, jamais un extrait du ticket. Le passage suivant lit les commentaires du ticket (marque
`optio-dispatch, écarté`) et se tait ; un autre motif donne un nouveau commentaire. Sans `--apply`, le commentaire
est seulement prévu (`notices` de la sortie JSON). Les écarts normaux (assigné, bloqué, label, travail existant) ne
sont pas commentés. Les zones ne sont pas assouplies : le filtre reste une recherche de terme dans le titre et la
description, même en simple mention (« garde de secrets », chemin cité en passant), comme dit dans
[optio-triage.md](optio-triage.md). Reformuler la mention ou traiter le ticket hors Optio est un choix de Paul.

Ordre de prise (PLT-1058), dans cet ordre :

1. les tickets Urgent (dommage en cours) ;
2. les tickets avec le label Linear `Rangé`, dans l'ordre manuel de Linear (`sortOrder`), puis priorité et ancienneté ;
3. tous les autres : priorité, nombre de tickets ouverts débloqués, ancienneté.

Pour ranger : ouvrir une vue Linear filtrée sur `Rangé` avec le tri « Manual » et glisser les tickets. Poser le label
fait entrer un ticket dans la liste, le retirer l'en sort. Chaque ticket a une position manuelle, même jamais rangé :
c'est le label qui dit qu'elle compte. L'ordre manuel est commun à tout l'espace Linear
([Display options](https://linear.app/docs/display-options)). Un ticket rangé mais bloqué ou réservé est toujours écarté.

Le seul tri est celui de `select-actions.sh` ; `triage.py` le lui demande avec `--order`. Une relation bloquante
entrante se lit dans `inverseRelations.issue`.

Les revues et corrections ne concernent que les PR de `--repo-url` (kube-ops). Les PR des autres dépôts ne donnent
ni revue ni correction : elles ont les reprises et les clôtures décrites plus bas. Leur tâche de code reçoit la consigne AUTRE-DEPOT
([optio-intake.md](optio-intake.md)) : l'agent merge lui-même sa PR, sauf les exceptions qu'elle liste. Cette
règle n'est portée que par la consigne : le script ne contrôle ni le diff ni le merge.

## Dépôts sans merge (PLT-573)

Le merge de `website` et d'`Atlas` reste humain. La liste `NO_MERGE_REPOS` du script protège ces deux dépôts,
même sans fichier de release. L'agent ouvre la PR et fournit les preuves requises par le dépôt.

**Dépôts admis sur Pi (PLT-639).** Les dépôts de `pi.admit` dans
`pi-release.json` rejoignent cette liste dès la lecture de la release : aucune tâche LLM ne reçoit la consigne
AUTRE-DEPOT ou REPRISE. Aucune consigne ne demande de merge ; seule la consigne de code, donnée à toute tâche de ticket
kube-ops (Pi ou Claude Code), demande le passage en prête d'une PR ordinaire et finie (PLT-1027). La classe « faible risque » de D-2026-12-01-01, suspendue par PLT-1027, n'a plus de code (PLT-915) :
une PR verte d'agent-harness n'a de reprise que si le panneau des PR montre un commentaire ou une revue en
commentaire de Paul ou de la factory, où un refus « **[CHANGES REQUESTED]** » peut se trouver. Sinon, le ticket
est prévenu comme pour les autres dépôts sans merge.

* Une tâche de ticket Claude Code d'un dépôt de `pi.admit` n'est jamais relancée par `/retry` : Optio rejouerait la
  consigne enregistrée, qui peut ordonner un merge. Le ticket est prévenu ; le triage le remet en Todo et une tâche
  neuve reçoit la consigne actuelle.
* Un dépôt principal (`--repo-url`) sans merge LLM ne reçoit ni revue ni relance de revue : la consigne REVUE merge.
* Dépendance : la règle n'existe que si le passage lit la release. Le travail planifié « Orchestrateur sans LLM »
  (Optio, ae417dc8) télécharge `pi-release.json` depuis `main` et s'arrête si le téléchargement échoue
  (`curl -f … || exit 1`), puis lance `dispatch.sh --apply --pi-release`. Sans `--pi-release`, ou avec `pi.admit`
  vide, agent-harness retombe sur les consignes AUTRE-DEPOT et REPRISE (sans merge depuis PLT-1027).
  « Admission retirée » désigne seulement le retrait pour un passage par `dispatch.sh` (preuve, credential).

**Risque temporairement accepté, pas une sécurité validée** (D-2026-12-01-01, durcissement PLT-694). Le jeton
d'installation de l'App factory donné à chaque tâche (Optio 0.26.4 : limité au dépôt, toutes les permissions de
l'installation) peut merger toute PR et pousser sur la branche par défaut. Les dépôts privés n'ont ni ruleset ni
protection (plan gratuit). Les règles ci-dessus sont une consigne et une sélection du dispatcher, côté client.

* la tâche de ticket reçoit la consigne SANS-MERGE ([optio-intake.md](optio-intake.md)) au lieu de la consigne
  AUTRE-DEPOT ;
* une PR n'est reprise que pour corriger la CI ou un conflit (consigne REPRISE-SANS-MERGE) ; une PR verte n'est
  jamais reprise pour être mergée ;
* une PR verte et sans conflit fait l'objet d'un seul commentaire sur le ticket, « PR prête, merge attendu », avec
  le lien de la PR. Le commentaire porte la marque `optio-dispatch, PR prête, merge attendu : <dépôt>#<n>` : le
  passage suivant relit les commentaires du ticket et se tait. Le ticket n'est pas changé d'état : la fusion
  GitHub de Linear le ferme au merge, comme pour les autres dépôts.

Une consigne absente des instructions (fichier de `docs/operations/optio-intake.md` trop ancien) fait échouer le
passage : aucune tâche d'un dépôt sans merge n'est créée, l'erreur est comptée.

## Origine du ticket (PLT-1027)

Un ticket est ordinaire si son créateur Linear (`creator.id`) figure dans `ordinary_creators` de `pi-release.json`
et si ni son titre ni sa description ne portent de réserve : ligne « Merge réservé à Paul », `MANDAT`, « ne pas merger »
(même règle que le mergeur, [factory-merge.md](factory-merge.md)). Dans tous les autres cas (autre créateur, créateur
absent ou illisible, liste absente, réserve écrite), quel que soit le dépôt, le prompt impose : PR en brouillon à la fin,
« Refs » au lieu de « Fixes », et une ligne « Merge réservé à Paul » dans la description de la PR : celle du ticket, ou
« demande d'utilisateur », ou « demande du ticket ».

Un automate qui écrit un ticket à partir d'un texte ou d'une mesure extérieurs y met lui-même la ligne : relevé Proxmox et
causes récurrentes du triage. Un sous-ticket du triage reprend la réserve de son parent ; si le créateur du parent n'est
pas dans la liste, il porte « Merge réservé à Paul : demande d'utilisateur ». Si l'origine du parent est illisible, le
triage ne découpe pas ([tickets d'investigation](optio-triage.md#tickets-dinvestigation-grafana-plt-976)).

**Condition (PLT-1056).** Une entrée ouverte à un utilisateur ou à l'agent personnel crée ses tickets avec une
identité Linear distincte, jamais celle de la liste. Ce contrôle ne vaut que sous cette condition : il lit le compte qui a
créé le ticket, pas la personne à l'origine de la demande.

## Admission de nouvelles tâches Pi

Le planificateur accepte un fichier local `--pi-release`. Il part de l'export
`python3 scripts/ticket_context.py --factory-repos --json` d'Atlas et ajoute l'objet `pi`.

| Champ | Valeur |
|---|---|
| `owner`, `repos` | Export Atlas avec `name`, `entrypoint`, `factory_profile`, `factory_merge` pour chaque dépôt |
| `ordinary_creators` | Identifiants Linear opaques des créateurs dont les tickets sont ordinaires ([origine du ticket](#origine-du-ticket-plt-1027)). Ni nom ni e-mail |
| `pi.image` | Référence OCI de l'image de pod Optio dérivée, épinglée par `@sha256:<digest>` |
| `pi.bundles` | Objet qui associe chaque profil admis à la référence OCI épinglée de son bundle |
| `pi.admit` | Noms des dépôts autorisés à démarrer de nouvelles tâches d'implémentation en Pi. Comparaison insensible à la casse |

L'essai à blanc détaille `agentType: "pi"`, profil, image et bundle des tâches admises. Une release invalide
arrête le passage avant tout appel réseau : ses exceptions de merge humain sont illisibles. En mode écriture, un
`OPTIO_PI_CREDENTIAL_ID` absent désactive Pi pour tout le passage ; l'identifiant doit être un UUID. Le dispatcher
ne demande plus de tâche canari artificielle à chaque changement d'image (décision PLT-671 du 02/12). La sélection
Pi reste limitée à `pi.admit`, filtrée par le coupe-circuit PLT-691, et le pod ne démarre qu'avec les digests déclarés
dans la release. Une preuve runtime préalable n'est pas exigée : l'absence de `pi.evidence` ne limite pas les tâches
réelles suivantes. `pi.evidence` est un registre d'observation postérieure ; une preuve absente, périmée ou
indisponible est signalée sans désactiver l'admission ni faire échouer le dispatch.
Une preuve n'est courante que si son `optio` égale `pi.optio` ; `optio-pi-release-test.sh` impose que `pi.optio`
soit la version du chart Optio, à changer dans la même PR que la montée.
Le digest effectivement chargé reste à vérifier par un observateur autorisé via
`status.containerStatuses[].imageID` ; l'API de tâche Optio ne l'atteste pas. Le dispatcher envoie
`agentType: "pi"`, `metadata.agentOptions.piModel` et
`metadata.agentOptions.credential: "secret:<id>"` à l'API Optio. `autoMerge` reste à
`false` (`autoResume` aussi, sauf la reprise native d'agent-harness ci-dessous), et `maxRetries` vaut `0`. La session Pi ouvre une PR sans la fusionner. Pi reçoit les mêmes alias
Agentgateway (`text/strong`) que les tâches existantes ; `code/frontier` n'est admis par aucune clé Optio.
L'export Atlas peut ajouter des exceptions de merge humain, y compris pour les tâches qui restent sur Claude.

**Admission et observation runtime**

1. Publier et vérifier les digests d'image et de bundle. Pour l'admission d'un dépôt, préparer une PR réservée
   qui met à jour ensemble `pi-release.json` et `pi-image.yaml`. Il n'y a pas de canari artificiel par image ni de
   preuve préalable obligatoire. La réussite de tâches réelles est observée après leur exécution ; elle ne constitue
   pas une condition administrative pour les tâches suivantes. Le registre optionnel `pi.evidence` conserve des
   références de tâche, d'image et de version Optio pour vérification best-effort du dépôt, de la PR et de la ligne
   `FACTORY_PI_EVIDENCE`. Une erreur de lecture ou un écart de preuve produit un avertissement, sans changer
   `pi.admit`, les quotas ou le coupe-circuit. L'image reste épinglée au digest. Le binaire `pi` doit accepter la
   commande native
   d'Optio et produire ses événements JSONL `message_end` et `agent_settled`. L'adaptateur v0.26.9 passe
   `OPTIO_TASK_ID`, `OPTIO_REPO_URL` et `OPTIO_PROMPT`. Il exécute `pi --print --mode json` avec
   `--no-extensions` et le seul MCP intégré. Le binaire dérivé relie ce contrat au bundle et au profil
   résolu depuis le dépôt. Le dispatcher ne transmet ni l'image ni d'environnement personnalisé par tâche.
   [Commande native Optio](https://github.com/jonwiggins/optio/blob/v0.26.9/apps/api/src/utils/pi-command.ts)
   · [Adaptateur Pi](https://github.com/jonwiggins/optio/blob/v0.26.9/packages/agent-adapters/src/pi.ts)
2. Donner l'image Pi aux seuls dépôts explicitement sélectionnés par la politique
   `k8s/infrastructure/security/optio-agents/pi-image.yaml` (MutatingAdmissionPolicy). Elle remplace, à la
   création du pod, l'image du conteneur `main` par le digest publié et ajoute le secret de tirage
   `optio-ghcr-pull`. Aucun preset, aucune valeur `agent.image` et aucun autre pod ne changent. Le preset
   d'Optio ne convient pas : le worker v0.26.9 passe le preset seul, et le préfixe et le tag sont communs à
   tous les presets. L'image doit dériver d'une image d'agent qui contient un compilateur C
   (`optio-agent-node`) : `go test -race` en a besoin, `optio-agent-base` n'en a pas. Go vient du dépôt
   (`.optio/setup.sh`) ou de l'image. Un pod déjà actif garde son image : attendre sa suppression par Optio
   (inactivité), puis relever `status.containerStatuses[].imageID` du pod neuf avec une identité de lecture autorisée.
   [Worker Optio](https://github.com/jonwiggins/optio/blob/v0.26.9/apps/api/src/workers/task-worker.ts)
   · [Pool de pods](https://github.com/jonwiggins/optio/blob/v0.26.9/apps/api/src/services/repo-pool-service.ts)
3. La clé virtuelle `optio-pi` et la ligne privée `OPENAI_API_KEY` sont posées par GitOps
   ([optio-gateway.md](optio-gateway.md)). Lire `credential=secret:<uuid>` dans le journal du dernier Job
   `optio-secret-sync`. Donner au dispatcher seulement cet UUID par `OPTIO_PI_CREDENTIAL_ID`. Le binaire
   contacte l'URL d'Agentgateway inscrite dans le plan compilé du bundle. Le choix explicite du credential
   évite le repli d'Optio vers toutes les clés de fournisseurs disponibles. La tâche ne doit sélectionner
   aucun secret de pod (`podSecrets` absent). Vérifier le modèle servi (métrique de la passerelle,
   `api_key="optio-pi"`) et l'absence de clé fournisseur brute ou d'identité de production dans la tâche.
   [Sélection du credential](https://github.com/jonwiggins/optio/blob/v0.26.9/apps/api/src/services/pi-provider-secrets.ts)
4. Après le merge de l'admission, observer les tâches réelles : UUID Optio, version du worker, modèle/route
   Agentgateway, dépôt, PR, digest d'image chargé, événements de fin et résultat des checks. Enregistrer les tâches
   observées dans `pi.evidence` pour l'audit ; ne pas en faire un prérequis d'admission. Le retour arrière consiste à
   retirer le dépôt de `pi.admit` par PR
   réservée ; le coupe-circuit continue à suspendre automatiquement une admission en cas d'échec qualifié.

Les nouvelles revues et reprises de PR restent sur Claude. Les corrections CI d'un dépôt admis en Pi partent en Pi
(PLT-682). Les tâches Pi en échec sont reprises sous les mêmes plafonds que les tâches Claude Code (PLT-681) : le
bridge accepte `--session-id` et conserve la session Pi dans le répertoire Git administratif du worktree. Les reprises d'une tâche Claude
consomment le même ID d'Optio. Vider `pi.admit` ou retirer `--pi-release` remet les nouvelles
tâches sur Claude sans conversion des tâches existantes. Pour rendre au dépôt canari l'image amont, une
fois ses tâches Pi terminées : revert de la politique `pi-image.yaml`, puis suppression du pod inactif par
Optio. Aucun preset ou réglage du travail planifié n'est changé par ce raccord.

Reprise native bornée (PLT-773, PLT-915) : les tâches de ticket (Pi ou Claude Code) de tout dépôt de la liste native, dépôt
principal kube-ops compris, sont créées avec `autoResume: true`. Optio les reprend
seul sur conflit, CI rouge ou demande de changement, 3 fois au plus ; le dispatch ne crée ni `[CORRIGE PR-N]` ni
`[REVUE PR-N]` pour elles.
que la reprise native doublerait. Le dispatch ne crée aucune `[REPRISE …]` sur une tâche portant déjà
`autoResume=true`, même si la liste des dépôts natifs est vidée ; seule exception, une demande de changement
qu'Optio n'a pas reprise (ci-dessous). Il garde la reprise d'une PR verte (PLT-639),
la reprise d'une PR rouge ou en conflit d'une tâche qui n'a pas le drapeau (créée avant lui), les relances et
le claim ; `autoMerge` reste `false`.

« Request changes » sur une tâche native (PLT-963, Optio 0.30.0) : Optio peut enregistrer la demande sans reprendre
la tâche ([optio#812](https://github.com/jonwiggins/optio/issues/812)). Dix minutes après la demande, si rien n'est
reparti, le dispatch relance cette même tâche (`POST /api/tasks/:id/force-restart`, consigne de reprise). Aucune
seconde tâche n'est créée : Optio arrête l'agent précédent. L'API accepte aussi `needs_attention` et `failed` : le
dispatch relit donc la tâche juste avant l'écriture et exige `pr_opened`, sans reprise depuis le plan. Rien ne repart
dans ces cas : tâche en cours ou rendue à un humain ; reprise ou relance déjà faite depuis la demande ; commit de tête
postérieur à la demande ; tête, date ou historique illisibles ; demande d'un tiers sur un dépôt public ; CI rouge,
conflit ou checks en attente ; dépôt hors de `OPTIO_NATIVE_RESUME_REPOS` ; tâche Pi d'un dépôt non admis à ce passage
(suspendu, coupe-circuit illisible, credential absent) ; tâche Claude Code d'un dépôt admis sur Pi, dont la consigne
enregistrée peut ordonner un merge (PLT-639) : le ticket est prévenu. Plafond : le dispatch ne relance plus une PR
reprise 3 fois, reprises natives comprises, et prévient le ticket. La relance remet à zéro le compteur propre à Optio :
au pire 6 reprises par PR (2, la 3e par le dispatch, puis 3 natives). Une relance finie sans nouveau commit reste
« déjà reprise » : elle ne repart pas et le ticket n'est pas prévenu ; une nouvelle demande de changement la rouvre.
Limite : les PR de kube-ops (dépôt principal) ne sont pas lues par les reprises du dispatch.
Coupe-circuit : `OPTIO_NATIVE_RESUME_REPOS=""`. Quand optio#812 est corrigé, Optio reprend avant le délai et cette voie
ne fait plus rien.

La reprise native ignore le brouillon (PLT-1027, Optio 0.26.12, `decideFromPrStatus` : conflit, CI rouge, « Request
changes »). Elle reçoit le prompt amont (sans `gh pr ready` ni merge), puis la consigne d'origine de la tâche : une
tâche créée avant PLT-1027 garde l'ancienne. Avant de corriger la branche d'une PR en local : `optio_list_work`
(`kind: run`), puis `optio_control_run` `cancel` sur chaque tâche de ce `prUrl` (et `[REPRISE <dépôt>#N …]`) qui n'est
ni `completed`, ni `failed`, ni `cancelled`, `pr_opened` compris ; relire la liste. Une tâche `cancelled` n'est plus
reprise (`reconcile-repo.ts`, `cancelled_no_intent`). Limites : `cancel` ne ferme pas la PR et ne supprime pas la
branche ; il est refusé en `pending` et `provisioning` (attendre `queued` ou `running`) ; l'arrêt est asynchrone, donc
vérifier ensuite que la tête de la PR ne bouge plus.

Coupe-circuit, deux variables distinctes :

- `OPTIO_NATIVE_RESUME_REPOS=""` dans le job dispatch : plus de tâche native créée. Les tâches déjà créées
  avec `autoResume=true` restent réservées à Optio et ne sont pas reprises par le dispatch. Le transfert au
  dispatch n'est sûr qu'après avoir annulé la tâche Optio (l'API 0.26.12 ne modifie pas `autoResume` d'une tâche
  existante).
- `OPTIO_MAX_AUTO_RESUMES` (déploiement Optio) : plafond par défaut, surchargé par le plafond du dépôt dans Optio
  (`maxAutoResumes`). L'UI du dépôt agent-harness n'expose pas cette valeur : plafond effectif 3 NOT_PROVEN tant
  qu'il n'est pas confirmé dans une vue qui la montre. `0` ne coupe pas un dépôt qui a sa valeur ; il ne rend
  pas non plus les REPRISE au dispatch. Pour arrêter les nouvelles reprises natives : vider la première variable.

Après plafond : `needs_attention`, reprise manuelle (un Resume de Paul rend 3 reprises de plus). La reprise
native n'applique ni `quota.jq` ni `owner_gate_verdict` : le quota passerelle/abonnement n'est pas refroidi
après 429 et une porte propriétaire rouge peut provoquer jusqu'à 3 reprises inutiles. Le dispatch conserve
ces gardes pour ses propres reprises. Ces limites justifient le périmètre Pi seulement ; tout travail dépendant
de l'abonnement Claude reste en attente ou est transféré explicitement vers Pi/MiniMax avant sa prise.

**Release versionnée.** La release du travail planifié est
[`scripts/optio/pi-release.json`](../../scripts/optio/pi-release.json) : export Atlas, image et bundles par digest,
les dépôts admis, et aucun secret. Le travail planifié la télécharge depuis `main` comme `dispatch.sh`, et reçoit
`OPTIO_PI_CREDENTIAL_ID` (UUID du credential, pas sa valeur) dans sa commande. `tests/harness/optio-pi-release-test.sh`
vérifie la forme, les épinglages, l'égalité avec l'image de `pi-image.yaml` et le bundle du profil admis.
Ajouter un dépôt ou changer une image : PR réservée avec les références épinglées ; pas de canari artificiel.
Correspondance dépôt → profil → bundle : le champ `factory_profile` de `repos` (export Atlas) choisit la clé de `pi.bundles`.
Admis (PLT-960, décision de Paul du 19/12 : tous les dépôts du catalogue, durcissement ensuite) : `agent-harness` (profil
`harness`), `website` (`web`), `kube-ops` (`gitops`), `Atlas` (`atlas`), `homelab-infra` (`iac`), `ha-config` (`home-assistant`), `terraform-provider-polyfin` et
`terraform-provider-aiostreams` (`go-provider`), tous avec un bundle publié (agent-harness#294). `content-factory` est retiré (D-2026-12-22-05, condition 8).
Risque connu : le durcissement (kube-ops#2781, #2779) n'est pas fait, et yamllint est absent du profil `home-assistant` (NOT_PROVEN). La liste du
sélecteur de `pi-image.yaml` est exactement `pi.admit` (mutation et garde), vérifiée par `optio-pi-image-test.sh`.
Aucun dépôt rattachable du catalogue n'est hors admission. Un dépôt du catalogue sans `factory_profile` (Orilue, mes-mots, dev-toolchain) n'est pas rattachable.
Une admission absente du manifeste reste sur Claude Code, sauf pour kube-ops, dont les tickets attendent. Retour arrière : vider `pi.admit` dans ce fichier
(effet au passage suivant) ;
retour complet : retirer `--pi-release` de la commande du travail planifié.

## Places

Seuls les travaux qui consomment un agent comptent : `pending`, `queued`, `provisioning`, `running` et tout état
inconnu. `pr_opened`, `needs_attention`, `waiting_on_deps` et les états terminés ne prennent aucune place. Les
places libres sont servies dans cet ordre : reprises de PR d'autres dépôts, reprises de ticket, nouveaux tickets.

## Tâche figée (PLT-651)

Une tâche est **figée** quand elle est `running`, sur le cluster, et que son `lastActivityAt` (Optio 0.26.4 : dernier
événement lu de l'agent, posé aussi à l'entrée en `running`) date de plus de 3 h (`STALE_IDLE_HOURS`). L'âge de la
tâche ne compte pas. Une tâche `pending`, `queued`, `provisioning` ou d'état inconnu n'est jamais figée ; une date
absente, illisible ou future non plus.

Au plus **2** tâches figées (`MAX_STALE_RELEASED`) sortent du décompte des places. Le total des tâches actives que le
dispatch peut créer reste donc borné à places + 2 (5 avec 3 places), quel que soit le nombre de tâches figées. La
tâche figée n'est ni annulée ni relancée. La garde quota compte encore les tâches figées. Les deux scripts appliquent
la même règle (`scripts/optio/select-actions.sh` et `scripts/optio/dispatch.sh`).

Le ticket reçoit un avis par tâche figée : marque `optio-dispatch, tâche figée`, ticket, tâche, durée sans activité,
état. Un avis déjà posé pour la tâche la fait taire. Sans `--apply`, l'avis est seulement prévu (`notices`).

Limite : un outil long qui n'écrit aucun événement pendant 3 h rend la tâche figée à tort ; la borne limite l'effet à
2 tâches de plus. L'arrêt d'une tâche reste un geste humain.

## Rôles inutiles et conflits (défauts du 01/12)

| Défaut | Règle |
|---|---|
| D1 conflit masqué | une PR de ce dépôt que l'API Optio dit `mergeable=false` est en conflit, même avec un verdict de checks « cleared » : correction (3 au plus, puis un avis), aucune revue. `mergeable` inconnu : rien |
| D2 revues en double | aucune revue créée ni reprise tant qu'une revue ou une correction de la PR est active |
| D3 vérification impossible | pas de tâche de vérification quand le ticket « exige / depuis / sur le Mac » (casse ignorée), quand son critère exige une preuve USER (ligne « Niveau: … USER », « USER par Paul » ou « geste de Paul », PLT-951) ou qu'il porte `Needs-operator` (avis « exige une preuve USER » ou « label Needs-operator »), quand le ticket contient le mot `RUNTIME` en majuscules (avis « preuve RUNTIME sans mesure fournie », PLT-956 : le pod ne lit que la PR et le dépôt), ni avant la fin d'un délai « N h après » ou « N jours après », compté depuis le commentaire du triage. Le ticket reste en Todo et reçoit un avis « pas de tâche (raison) », une fois par raison. La lecture est textuelle : une autre formulation n'est pas reconnue |
| D4 tâches périmées | hors dépôt principal, une tâche `needs_attention` dont la PR est mergée ou fermée est annulée (10 lectures au plus par passage). Une reprise finie sur la tête ne bloque plus un conflit apparu ensuite : nouvelle reprise après 1 h, 3 au plus, jamais sur un brouillon |
| D5 check indicatif | un échec de `stateful-plan` seul (non requis par la protection de branche ; un retrait voulu s'écrit dans `scripts/plan/exceptions.tsv`) ne lance aucune correction (`ADVISORY_CHECKS`). Les autres checks, requis ou non, sont corrigés. La consigne de merge ne change pas : un check rouge interdit toujours le merge |

## Quota MiniMax mesuré (PLT-950)

En tête de passage (avant le calcul des places), le dispatch lit l'état réel du quota MiniMax dans le Prometheus du
cluster (`PROMETHEUS_URL`, défaut `http://kube-prometheus-stack-prometheus.monitoring.svc.cluster.local:9090`, une
requête `GET /api/v1/query`) : `minimax_quota_status`, `minimax_quota_end_time_ms` et l'étiquette `used_percent` de
`minimax_quota_usage_info`, modèle `general`, fenêtres `5h` et `weekly`, plus `minimax_quota_api_status_code`
([minimax-quota.md](minimax-quota.md)). Le flux est ouvert par la politique `optio-agents` (egress vers les pods
`prometheus` du namespace `monitoring`, port 9090 seul).

| Mesure | Effet sur la réserve « passerelle » (MiniMax, Pi) |
|---|---|
| une fenêtre au statut 2 (épuisée) | aucun lancement ni reprise ; ligne `quota MiniMax <fenêtre> épuisé jusqu'à <reset ISO>` dans le journal et dans `skipped` ; reprise au premier passage après le reset |
| fenêtres au statut 1 ou 3 | la déduction par échecs n'est plus lue pour cette réserve (un échec récent ne bloque plus) |
| paliers sous l'épuisement (statut 1) | régulation PLT-993, ci-dessous |

**Échec fermé.** Réponse illisible, métrique absente ou périmée (Prometheus ne sert plus un échantillon de plus de
5 min), `api_status_code` absent ou non nul, pourcentage illisible : aucune mesure, la garde PLT-603 ci-dessus reste en
vigueur à l'identique, avec une tâche au plus sur la passerelle (PLT-993). La réserve « abonnement » (Claude Code) n'a pas de métrique : elle
garde la déduction par échecs dans tous les cas.

## Régulation par les métriques (PLT-993)

Un seul mécanisme avec le coupe-circuit Pi : `pi-breaker.sh throttle` décide, `pi-breaker-policy.json` (`throttle`) porte
tous les seuils, le dispatch lit les signaux et applique. Sans modèle ; une ligne `régulation : …` par signal et par
passage sur stderr. Un frein ne fait qu'ôter des lancements ; il ne change jamais le moteur ni la réserve d'une tâche.

| Signal | Frein | Mesure absente, illisible ou périmée |
|---|---|---|
| fenêtre MiniMax 5 h | tâches en vol sur la passerelle : 2 dès 50 %, 1 dès 60 %, aucune dès 70 % ([réserve de `factory-review`](minimax-quota.md#réserve-pour-factory-review)) | 1 tâche au plus |
| fenêtre MiniMax hebdomadaire | 1 dès 70 %, aucune dès 75 % (même réserve) | 1 tâche au plus |
| jetons `optio-pi` sur 24 h | tâches Pi en vol : (80 M − consommé) / 12 M ; budget nommé dans le journal ; un ticket Pi attend, il ne passe pas sur Claude Code | 1 tâche Pi au plus |
| file de revue | plus de 5 tâches `needs_attention` ou plus de 10 `pr_opened` dans Optio : seulement les titres « Preuve », « Prouver », « Vérification », « Vérifier » | sans objet : `/api/tasks` illisible arrête le passage |

Les tâches déjà lancées comptent dans ces plafonds (les figées rendent leur place, comme plus haut). Mesure du 21/12 :
trois tâches lancées à 69 % ont vidé la fenêtre avant le relevé suivant, d'où 10 % par tâche ; une tâche Pi a consommé
12,8 M de jetons, d'où 12 M. Les vérifications RUNTIME et les reprises de PR passent malgré la file de revue :
elles vident la file. Politique `throttle` illisible : 1 tâche au plus sur la passerelle, 0 si une fenêtre est
épuisée, erreur comptée. Chaque requête Prometheus a un délai de 10 s. Le test vérifie que 80 M est aussi le
budget de `agentgateway/resources.yaml`.

Le dispatch n'a aucun frein en euros : les modèles des tâches sont sur abonnement. Le budget de jetons par clé de la
passerelle (`agentgateway/resources.yaml`) borne les tâches qui passent par elle.

Limites : la file « In Review » est lue par les PR ouvertes d'Optio, pas par l'état Linear ; la reprise native d'Optio (`autoResume`) et
les travaux planifiés ne passent pas par le dispatch ; `increase()` ignore les jetons du premier relevé après un
redémarrage de la passerelle.

## Garde quota (PLT-603)

Repli depuis PLT-950 pour la réserve passerelle (mesure absente), et garde permanente de l'abonnement Claude.

Quota vide, un lancement ne produit que des 429 : 430 réponses 429 relevées le 29/11, et une relance de PLT-483 sur
un quota vide. Le dispatch déduit l'état du quota de `GET /api/tasks`, sans appel au modèle, sans clé et sans appel
réseau de plus.

**Signal** : une tâche `failed` dont le verdict de quota est reconnu. La reconnaissance est partagée
(PLT-750, `scripts/optio/quota.jq`) : la cause du fournisseur (`usage limit`, `weekly limit`, `429` seul) avant
`Agent stderr`, la cause du runner Pi `rate_limited: gateway 429` (PLT-680) ou `quota_exhausted:` (PLT-671,
agent-harness#170) en tête du message ou au début de sa dernière ligne non vide (événement `pi_runner_error`).
La même chaîne ailleurs dans stderr ne compte pas. Le dispatch calcule ce verdict une fois, à la lecture des
données, et le transmet au sélecteur : la garde, la reprise et la sélection reconnaissent la même cause. La date est
`completedAt` (repli `updatedAt`). La plus récente compte.

| Âge du dernier échec | Effet |
|---|---|
| moins de 30 min | aucun lancement : ni tâche, ni revue, ni correction, ni reprise, ni vérification |
| 30 min à 6 h | un lancement à la fois (essai) ; rien tant qu'un essai est en file ou tourne depuis moins de 15 min |
| 30 min à 6 h, et un agent lancé après l'échec a abouti ou tourne depuis 15 min | normal |
| plus de 6 h, aucun échec, ou état illisible | normal |

**Par réserve (PLT-659)** : la garde est calculée et appliquée séparément pour chaque réserve de quota.
`abonnement` : tâches Claude Code Sonnet ou Opus (labels `agent:claude`, `agent:opus`, owner `workspace`).
`passerelle` : tout le reste, MiniMax `text/strong` de Claude Code et Pi, qui passent par la même passerelle et le
même fournisseur. Un échec de quota ne retient que les lancements de sa réserve (essai compris) : un abonnement vide
ne bloque plus les tickets MiniMax (constaté après kube-ops#2342), et inversement. Les tickets d'un abonnement fermé
ne sont pas donnés au sélecteur. Les autres lancements d'une réserve au plafond sont écartés après le plan, dans
l'ordre d'écriture. Le sélecteur rend tous les tickets éligibles (`--all-eligible`) et les places sont données après
les plafonds (PLT-993) : un lancement écarté laisse sa place au ticket suivant d'une autre réserve, dans l'ordre de
priorité, 5 tickets au plus par passage. Aucun lancement ne change de réserve : jamais vers MiniMax, jamais vers une
clé payante.

Annulations, clôtures, verdicts et commentaires Linear continuent. L'action écartée apparaît dans `skipped` avec
`id` `quota` (raison préfixée par la réserve) et, pour chaque lancement retiré, son nom et la raison
« quota <réserve> : … » ; la raison est aussi écrite sur stderr. Le code de retour ne change pas.

**La file ne reste pas bloquée** : un échec est oublié après 6 h (la fenêtre du forfait est de 5 h) ; une date
illisible ou située plus de 5 min dans le futur est ignorée ; si le calcul échoue, la garde est sautée, et les
plafonds de la régulation restent appliqués.

Limites : les messages ne donnent pas l'heure de retour du quota, le délai est donc fixe. Une tâche reprise perd son
`errorMessage` : si elle portait le seul échec connu, la garde s'ouvre au passage suivant. Optio v0.26.4 passe en
`pr_opened`, sans message, une tâche en échec qui a une PR : ce 429 n'est pas vu. Les échecs Pi sans la cause
`rate_limited: gateway 429` (PLT-680) et les travaux hors `/api/tasks` (Job planifié, agent persistant) ne sont ni
lus ni retenus. La garde ne couvre ni les tâches créées à la main ni le triage. Retour arrière : revert du commit.

## Ce que fait un passage

1. **Un passage à la fois** — verrou local `flock` (facultatif : le script continue sans, en le signalant).
   Un passage déjà en cours fait sortir le nouveau avec le code 3, sans rien créer.
2. **Une seule requête Linear** — GraphQL, filtrée côté serveur : label `wip:optio`, états `backlog` et
   `unstarted`, 50 au plus, sans pagination. Les clôtures et les blocages (ci-dessous) ajoutent une seule requête
   groupée. Les tâches figées (PLT-651) ajoutent une requête groupée de plus, pour les tickets concernés et
   leurs commentaires.
3. **La décision** — `scripts/optio/select-actions.sh` (PLT-522), la version testable des étapes 2 à 7 de la
   consigne. Le fichier local est utilisé quand il existe ; sinon il est téléchargé depuis `main`, le travail
   de commande n'ayant pas de dépôt cloné.
4. **L'état réel des PR** — relu avant toute revue, correction ou reprise, par l'API Optio
   (`GET /api/pull-requests`) ; repli sur GitHub sans jeton si la liste échoue, ne contient aucune PR de kube-ops
   ou en contient 50 ou plus (Optio omet en silence un dépôt en erreur). L'état mis en cache
   par Optio (`prState`) n'est jamais utilisé pour décider. Une PR fermée ou mergée : aucune création, et
   les revues ou corrections encore actives pour cette PR sont annulées (`POST /api/tasks/:id/cancel`).
   Une tâche `needs_attention` est aussi annulée quand elle est sans objet : revue ou correction terminée
   (« did not open a pull request »), ou tâche de ce dépôt dont la PR est fermée ou mergée. Son état est relu
   avant l'annulation. Tout autre motif (agent bloqué, CI en échec sur une PR ouverte) reste visible.
   Le sélecteur ne reçoit que les PR ouvertes : une PR fermée ne prend aucune des 3 places de revue ou de
   correction (PLT-537).
5. **Une création à la fois** — la liste des travaux est relue avant chaque création. Une création refusée
   par Optio est comptée et n'arrête pas les suivantes. Si le nom
   `[IDENTIFIANT]`, `[REVUE PR-N <sha8>]` ou `[CORRIGE PR-N k]` existe déjà, le script s'abstient et
   l'écarte avec la raison.
   Une revue, une correction ou une reprise relit aussi l'état en direct de sa PR
   (`GET /api/pull-requests/status`) juste avant sa création : PR fermée ou mergée entre la lecture du passage
   et la création, aucune tâche (PLT-659, `[CORRIGE PR-2324 1]` créée une minute après le merge). Une lecture
   impossible ne retient rien.
6. **Les reprises** — une tâche de ticket échouée sans PR est reprise, quel que soit son dépôt. Le ticket doit
   encore être à travailler (requête Linear `OptioRetry`) : non assigné, sans `Needs-operator`, `Différé` ni
   `attend:*`, sans bloqueur ouvert ; tâche de code avec `wip:optio` et état à faire ou « In Progress » ;
   vérification RUNTIME à faire, sans label `wip:`. Sinon, ou si le ticket est illisible : aucune reprise, aucun
   commentaire. Une revue ou une
   correction de kube-ops est reprise seulement si `errorMessage` contient `usage limit`, `429` ou la cause du
   runner Pi `rate_limited: gateway 429` (PLT-680), si la PR est
   ouverte (même tête pour une revue ; pour une correction, la plus récente d'une PR encore en échec ou en
   conflit). La même règle vaut pour une panne de pod (`Timed out waiting for pod`, `Pod needs recovery`,
   `Pod is recovering`). Plafond : 2 reprises ; 6 après un échec sur la limite du forfait, avec au moins 60 min
   depuis l'échec ; 6 après une panne de pod, avec au moins 30 min. Une tâche de ticket au plafond reste en échec et
   son ticket reçoit un commentaire, une seule fois. Le nombre de reprises est le plus grand de `retryCount` et du nombre d'événements `user_retry`
   (`GET /api/tasks/:id/events`) : Optio v0.26.4 n'incrémente pas `retryCount` pour une tâche de dépôt. Sans
   historique lisible, aucune reprise. L'état de la tâche et des PR est relu avant la reprise.
   **Reprise bornée (PLT-533)** — une tâche de ticket finie sans PR que cette règle ne reprend pas
   (`needs_attention`, ou `failed` d'un agent Pi) n'enterre plus le ticket : quand toutes ses tâches `[ID]…` sont
   dans ce cas, sans reprise en attente ni tâche de vérification, le sélecteur crée `[ID] <titre> (tentative N)`.
   Deux tentatives au plus hors échecs de quota (verdict partagé, PLT-750 : `usage limit`, `weekly limit`, `429`
   seul, causes Pi `rate_limited: gateway 429` — PLT-680 — et `quota_exhausted:` — PLT-671), six tâches au total ;
   au-delà :
   `tentatives épuisées`, aucune création. Le triage horaire libère le ticket (Todo, commentaire daté avec la
   catégorie de la cause, jamais un extrait de journal) et, au plafond, pose `Needs-operator` avec le geste attendu
   ([optio-triage.md](optio-triage.md)).
7. **Les consignes** — recopiées mot pour mot depuis `docs/operations/optio-intake.md` : la consigne de code
   (avec `IDENTIFIANT` remplacé par l'identifiant du ticket), la consigne REVUE, la consigne CORRECTION, la
   consigne AUTRE-DEPOT, la consigne REPRISE, la consigne SANS-MERGE, la consigne REPRISE-SANS-MERGE et la
   phrase de fin. La consigne dépend du dépôt : kube-ops reçoit la consigne de code ; un autre dépôt sans merge reçoit
   SANS-MERGE (ou REPRISE-SANS-MERGE) au lieu d'AUTRE-DEPOT (ou REPRISE). Un ticket kube-ops non ordinaire reçoit
   AUTRE-DEPOT ([origine du ticket](#origine-du-ticket-plt-1027)). Le fichier est lu quand `--instructions` le donne,
   sinon téléchargé depuis `main` par `raw.githubusercontent.com` (hors quota de l'API GitHub) ; il n'est
   téléchargé que s'il y a au moins une création à faire.
8. **Le modèle et le propriétaire** — tâche de Paul (`owner: me`) sur la passerelle. PLT-909 : une tâche de
   ticket qui part sur Pi demande `code/standard` (DeepSeek-Flash) ; avec le label `agent:strong` (ticket
   difficile), `code/strong` (MiniMax-M4). Un alias absent de `pi.models` (`pi-release.json`, ce que
   l'image épinglée admet) donne `text/strong`. Claude Code, la reprise d'un dépôt non natif et la
   vérification après merge gardent `text/strong`. Aucun repli automatique entre modèles.
   **Modèle auteur de kube-ops** : `factory-review` relit ce dépôt ; le dispatch n'y crée de tâche de ticket
   qu'avec `code/standard`, `sonnet` ou `opus` (liste fermée `AUTHOR_MODELS_MAIN`, aucun n'est l'alias du
   relecteur ; le modèle peut être le même, le relecteur étant un agent neuf, D-2026-12-28-07). Sinon (`agent:strong`, Pi non admis, `code/standard` absent de `pi.models`), aucune tâche : le
   ticket attend, sans commentaire ni erreur, avec la cause `author_model_not_admitted` au compte rendu, et ne
   prend aucune place. Les autres dépôts et la vérification après merge ne changent pas. Avant de basculer
   `text/strong` vers le modèle du relecteur, vérifier qu'aucune ancienne tâche Optio kube-ops en échec ne garde
   `text/strong` : `/retry` rejoue le modèle enregistré. PLT-607 : le label `agent:claude` donne Sonnet, le label `agent:opus` donne Opus, sur
   l'**abonnement Claude** : tâche de l'organisation (`owner: workspace`), `claudeModel` `sonnet` ou `opus`,
   fenêtre `200k`, sans credential. Une tâche de l'organisation ne reçoit ni la connexion privée de la
   passerelle ni les secrets de Paul ; Optio y injecte `CLAUDE_CODE_OAUTH_TOKEN` (`CLAUDE_AUTH_MODE` global
   `oauth-token`, prouvé au RUNTIME le 02/12 : jeton présent, `ANTHROPIC_API_KEY` absent du processus
   Claude Code). Ces labels gardent Claude Code même sur un dépôt admis sur Pi. Les tâches Pi restent
   `owner: me` (credential Pi privé, sinon `invalid_gateway_binding`). Quota d'abonnement épuisé : Claude
   Code échoue sur `usage limit` / 429, la garde quota retient alors toute création, puis la reprise suit le
   délai du forfait ; aucun repli vers une clé payante. Une ancienne tâche `code/frontier` (clé payante
   `optio-frontier`) n'est jamais reprise ; `OPTIO_FRONTIER_CREDENTIAL_ID` n'est plus lu.
9. **Le compte rendu** — la dernière ligne est un JSON : `{"tickets_read":n,"created":n,"reviews":n,
   "fixes":n,"retried":n,"cancelled":n,"skipped":n,"errors":n,"resumed":n,"closed":n,"notices":n}`. Une erreur d'API donne un code de retour non
   nul et n'est jamais passée en silence : le compte rendu des actions est alors affiché avec `errors` à 1.

## PR d'autres dépôts restées ouvertes (PLT-560)

Une tâche de ticket d'un autre dépôt dont l'agent a fini (`pr_opened`, `needs_attention`, `failed`, `completed` ;
jamais `cancelled`), sans autre travail actif pour le ticket, garde parfois une PR ouverte : la CI a fini après
l'agent, un check a échoué ou la branche est en conflit. La PR est la sienne (`prUrl`) ou, si la tâche n'a rien
enregistré, une PR dont le titre porte `(IDENTIFIANT)` ou `[IDENTIFIANT]`, créée pendant son exécution.

* `GET /api/pull-requests/status` relit la CI. Checks en attente (ou aucun check depuis moins de 15 min) : rien.
  PR en brouillon : rien.
* Sinon le script crée `[REPRISE <dépôt>#N <sha8> k]` avec la consigne REPRISE : corriger sur la branche, ou
  merger quand tout est vert, avec les mêmes exceptions que la consigne AUTRE-DEPOT. Un dépôt sans merge
  (`website`) n'est pas repris pour être mergé : une PR verte et sans conflit n'y donne aucune reprise, elle
  donne un commentaire sur le ticket (« PR prête, merge attendu »). De même (PLT-603) pour une PR verte d'un
  autre dépôt dont la description porte une ligne « Merge réservé à Paul : … » : les consignes AUTRE-DEPOT et
  REPRISE la demandent pour toute exception de merge. Le diff d'un dépôt privé n'est pas lu : sans cette ligne,
  la reprise part comme avant. Un conflit ou une demande de changement (`reviewStatus` de l'API Optio) est toujours
  repris, dépôts sans merge compris, dans la limite des 3 reprises. Un échec de CI aussi, sauf sur une PR réservée
  (PLT-659) : ses check-runs sont lus sur GitHub (`TRIAGE_GITHUB_READ_TOKEN` s'il est valide, sinon sans jeton pour un
  dépôt public). Seule une porte d'approbation de Paul en échec (`policy-check` sans approbation,
  `pr-scope-check`) : aucune reprise, avis « merge attendu » qui le dit. Un autre check rouge : reprise. Checks
  illisibles (dépôt privé sans jeton, le cas du Job actuel) : aucune reprise, l'avis le dit. Avant, agent-harness#154,
  #116, homelab-infra#868, #858 recevaient 3 reprises chacune pendant qu'elles attendaient Paul.
* Brouillon d'un autre dépôt : repris seulement sur une demande de changement d'un autre que Paul (auteurs lus par
  `GET /api/pr-inbox`). Refus écrit en commentaire : lu sur les dépôts publics (`terraform-provider-*`, anonyme) pour
  une PR verte réservée ; l'API Optio ne rend pas le texte des commentaires, donc sur un dépôt privé il n'est pas
  détecté, et l'avis « merge attendu » le dit.
* Demande de changement (PLT-603) : sur un dépôt public, seuls la factory et Paul comptent (auteurs lus par
  `GET /api/pr-inbox`) ; un tiers ne donne ni correction ni revue, seulement un avis. Auteurs illisibles : ni revue
  ni correction pour la demande. Une demande antérieure à la tête, déjà suivie d'une correction ou d'une reprise,
  n'en lance pas d'autre : le relecteur doit revoir. Dans ces trois cas, un check rouge ou un conflit reste corrigé. Sur kube-ops, une demande écartée (tiers,
  auteurs illisibles) ne masque pas un refus en commentaire de la factory ou de Paul sur une tête déjà revue.
* Auteurs de confiance : `SmadjaPaul` et `homelab-optio-factory[bot]`, noms exacts. Le panneau Optio rend l'App sans
  « [bot] » ni type : ce nom nu ne dicte rien, il fait seulement lire les commentaires.
* Un avis « [MERGE RÉSERVÉ À PAUL] » sans « sans défaut bloquant » ne refuse que s'il cite un défaut, hors des
  formules « aucun défaut ».
* Commentaires (PLT-603) : par passage, 2 lectures anonymes au plus pour kube-ops et 1 pour les autres dépôts
  publics, chaque PR en tête à son tour (kube-ops : puis les avis de moins de 30 min) ; aucune lecture quand le
  panneau Optio ne montre aucun avis de la factory ou de Paul. Un avis pas lu ne vaut jamais « aucun refus ». Un
  refus antérieur à la tête : corrigé sur kube-ops si une revue de la tête a fini sans avis plus récent ; ailleurs,
  signalé sans reprise.
* Plafond : 3 reprises par PR et une seule par tête (une reprise en échec est retentée après 60 min). Au plafond, ou
  quand une reprise a laissé la PR ouverte sur la même tête, le ticket reçoit un commentaire, une seule fois.
* Une reprise terminée sans PR est annulée : elle ne reste pas dans « Needs you ».

## Tâches mergées sans PR détectée (PLT-560)

Une tâche de ticket `needs_attention` avec « did not open a pull request » est close quand une PR du même dépôt,
attachée au ticket Linear après la création de la tâche et portant son identifiant, est mergée (état lu par l'API
Optio) et qu'aucune autre n'est ouverte. Optio 0.26.4 n'a aucune transition `needs_attention` -> `completed`
(seulement `running`, `queued`, `cancelled`) : la tâche est **annulée** (`POST /api/tasks/:id/cancel`).

Avant l'annulation, le ticket reçoit un commentaire avec l'URL et la tête mergée. Le dispatch ne change pas l'état
du ticket (PLT-533) : le lien Linear `closes` ne prouve rien seul. La clôture sur merge a une seule autorité, le
triage, qui relit la PR sur GitHub ([optio-triage.md](optio-triage.md)). Il n'écrit que si GitHub lie la PR à la
tâche (branche `optio/task-<id>` du même dépôt, auteur `homelab-optio-factory[bot]`) ; sinon, ou si la PR est
illisible, le ticket reste ouvert avec `wip:optio` et la clôture est un geste humain. Si l'écriture Linear échoue,
la tâche n'est pas annulée.

## Revues, corrections et reprises « sans PR » puis annulées (PLT-659)

Constat (72 h au 02/12) : environ 50 tâches réussies (`[REPRISE ...]`, `[CORRIGE PR-N k]`, `[REVUE PR-N sha]`)
finissent en `needs_attention` avec « Agent completed successfully but did not open a pull request », puis
passent à `cancelled` (exemple : `[REVUE PR-2325 9ba9f01b]` a mergé kube-ops#2325 à 11:23:46, `needs_attention`
à 11:24:48, annulée par le passage de 11:30).

Cause exacte (Optio 0.26.9, `apps/api/src/workers/task-worker.ts`, `shouldEscalateNoPr`) : toute tâche de dépôt
de type `coding` qui finit en succès sans PR nouvellement détectée passe `running -> needs_attention`
(déclencheur `completed_without_pr`). Seules les tâches `taskType: "review"` (sous-tâches internes d'Optio) y
échappent. `then: exits` ne change rien : c'est `autoResume: false`, posé par le dispatch hors des tâches de
ticket natives. Optio n'a aucune
transition `needs_attention -> completed` : la seule sortie est l'annulation. Le dispatch annule donc ces
tâches sans objet au passage suivant (étape 4 ci-dessus, `requires_state: needs_attention`) ; elles ne prennent
aucune place (`needs_attention` n'est pas compté). Le délai de 20 min à 2 h 30 mesuré est la durée de la tâche
elle-même, pas un retard du dispatch (`createdAt` -> annulation).

Aucun contournement par la forme de la tâche n'est sûr : sans `repoUrl`, l'agent n'a plus le jeton GitHub du
dépôt ; `taskType: "review"` change l'isolation et rattache le résultat à une tâche parente. L'état `cancelled`
de ces tâches n'est donc pas un échec : le bilan doit les lire comme des rôles finis (le `resultSummary` reste
lisible). Correctif durable : en amont, dans Optio (`shouldEscalateNoPr` sans escalade pour une tâche qui n'attend
pas de PR).

## Ticket en cours dès la tâche (PLT-584)

Après la création d'une tâche de ticket, le script fait passer le ticket à l'état « In Progress » (état de type
`started`, nom « In Progress » de préférence) : une mutation `issueUpdate`, sans commentaire. Le ticket sort de la
requête d'entrée (Backlog, Todo) : pas de double prise, et le tableau Linear montre le travail réel. Si l'équipe n'a
pas d'état `started` ou si Linear refuse l'écriture, un avertissement est écrit et la tâche reste créée. Sans
`--apply`, rien n'est écrit. Si la tâche échoue sans PR, le triage remet le ticket en Todo (orphelin, voir
[optio-triage.md](optio-triage.md)). La fermeture reste celle de la section suivante et du triage : Done sur preuve.

## Budget par tâche (PLT-603)

Mesure du 29/11 : médiane 64 requêtes par tâche, p90 163 ; PLT-483 a fait 396 requêtes, `error_max_turns`, puis
deux relances.

* **Consigne** (code, AUTRE-DEPOT, SANS-MERGE) : 150 requêtes au plus (budget Pi `repo-worker`, PLT-958), repli vers la 125e, plus petite tranche d'abord, PR en brouillon
  dès le premier commit, 2 sous-agents au plus. Fin de tâche (PLT-1027) : dans kube-ops (Pi ou Claude Code), l'agent attend
  la CI (cinq lectures au plus). Une PR ordinaire et finie passe en prête par `gh pr ready <numéro>` si les checks requis
  (hors factory-review) sont verts sur la tête, ou si l'attente est épuisée sans check rouge ; `factory-review` et
  `factory-merge` exigent ensuite les checks requis. Restent en brouillon : chemin réservé, ligne « Merge réservé à Paul »,
  demande d'utilisateur (D-2026-12-22-06), travail incomplet ou coupé par le budget, check rouge ou annulé, checks
  illisibles ou absents. Autres dépôts :
  brouillon jusqu'au GO d'une relecture indépendante. Une reprise repasse une PR prête en brouillon avant tout push et
  ne merge jamais. C'est une consigne : le
  script ne compte pas les requêtes. Les consignes de revue, correction, reprise et vérification ne changent pas.
* **Une seule relance** (D-2026-12-17-01) : le budget de tours est compté par ticket, sur les tâches sans PR.
  Après un premier `error_max_turns`, une relance : sur place (`/retry`, tâche Pi en échec) ou par une tentative
  neuve (PLT-533), jamais les deux. Au second, le dispatch ne relance plus et commente une tâche en échec ; le
  triage (une passe par heure, `5 * * * *`) pose `Needs-operator`. Exception : une tâche Claude Code en échec d'un
  dépôt admis sur Pi n'est pas relancée (PLT-639). Une reprise de PR (`[REPRISE …]`) arrêtée par ce budget n'est
  pas recréée sur la même tête. Les corrections (3 au plus) et les vérifications (3 au plus) gardent leur
  règle.
  **Par tranche** : une tâche qui a une PR (mergée, ouverte ou fermée) clôt la tranche (PLT-642). Le budget compte les tâches sans PR du ticket créées
  après sa dernière tâche à PR ; la tranche livrée ne compte pas. Seules comptent les tâches nommées `[PLT-n] …`, pas
  celles qui citent seulement le ticket. Deux arrêts comptés interdisent toute reprise sur place, quelle que soit la
  cause du dernier échec. Aucune reprise sur place non plus tant qu'une autre tâche du ticket occupe un agent. Au second arrêt de la tranche suivante, aucune
  relance ni tâche neuve ; quand la PR précédente est mergée, le triage pose `Needs-operator`.
  Le commentaire de plafond d'un arrêt dont la relance reste due est décidé après le sélecteur : posté seulement
  s'il écarte le ticket, différé tant qu'il ne l'écarte pas ou ne le juge pas (ticket en cours, ou retenu par la
  régulation, qui le retire de l'entrée du sélecteur). Un ticket bloqué ne reçoit aucun commentaire de plafond. Si
  le triage retire `wip:optio` avant que le sélecteur juge le ticket, le commentaire différé n'est jamais posté.
  **Ce qui compte** : une exécution dont la cause nomme `error_max_turns` avant la fin de stderr. Une panne de
  quota ou de pod ne consomme rien, même après plusieurs reprises. Optio efface `errorMessage` à la reprise : la
  cause des exécutions passées est lue dans le `message` des événements `failed` et `needs_attention` de chaque
  tâche sans PR du ticket (`GET /api/tasks/:id/events`), quel que soit son état, sauf jamais démarrée. Même règle dans `dispatch.sh` et `triage.py`. Cause
  inconnue : quand la tâche elle-même est arrêtée par ce budget, une exécution passée sans cause enregistrée
  compte aussi (pas de relance). Historique illisible : rien n'est relancé ni créé pour le ticket à ce passage.
  Une reprise manuelle par Paul est une exécution comme une autre : seule sa cause compte. Les plafonds de
  reprises sur place (2 ou 6) restent : après des pannes, la relance due peut passer par une tâche neuve.
* **Revue** (PLT-603) : la consigne REVUE vise 30 requêtes, lit la PR par `gh pr view/diff/checks`, sans clone,
  test ni skill de tâche ; ce qu'elle ne peut pas juger est un défaut. C'est une consigne, pas un plafond.
* **Brouillon** : une PR en brouillon n'est jamais relue. Quand plus aucun travail du ticket n'est actif, le ticket
  reçoit un commentaire, une fois (kube-ops : pas de revue `[REVUE PR-N …]` existante ; autres dépôts : la PR n'est
  pas reprise). La suite d'un brouillon revient à l'orchestrateur local : relecture indépendante, puis
  « Ready for review » après GO.
* **Limite connue** : Optio v0.26.4 passe en `pr_opened`, sans message d'erreur, toute tâche en échec qui a une PR.
  Une tâche coupée (429, budget) après l'ouverture du brouillon n'est donc pas reprise : elle donne ce commentaire.

### Plafond dur (réglage Optio, hors Git)

Optio v0.26.4 expose un plafond **par dépôt**, pas par tâche : `maxTurnsCoding` (défaut 250) et `maxTurnsReview`
(défaut 30), de 1 à 10000, passés à `claude --max-turns`
([constantes](https://github.com/jonwiggins/optio/blob/v0.26.4/packages/shared/src/constants.ts),
[route des dépôts](https://github.com/jonwiggins/optio/blob/v0.26.4/apps/api/src/routes/repos.ts),
[worker](https://github.com/jonwiggins/optio/blob/v0.26.4/apps/api/src/workers/task-worker.ts)). Un tour n'est pas
une requête : les sous-agents ajoutent des requêtes. Valeur proposée pour l'essai : `maxTurnsCoding` 150 sur chaque
dépôt (réglages du dépôt dans Optio). Ce commit ne change pas ce réglage. Retour : revenir à la valeur précédente.

`maxTurnsReview` ne vise que les tâches de type `review` d'Optio. Une tâche créée par `POST /api/tasks` garde le type
`coding` : les `[REVUE PR-N …]` du dispatch suivent `maxTurnsCoding` (lu dans le code v0.26.4 ; réglage courant non
lu).

## Refus du check `pr-scope-check` (PLT-580)

Aucun agent ne rend mergeable une PR refusée par ce seul check (plafond dur de taille ou ligne « Taille justifiée : » absente, chemin réservé, ligne « Reste : »). Pour les
PR ouvertes de kube-ops qui recevraient une correction, ou dont une revue ou correction a échoué, le dispatch lit les
checks et les statuts de la tête sur GitHub, sans jeton.

| Tête | Effet |
|---|---|
| seul `pr-scope-check` est en échec, même avec un conflit | ni correction, ni revue, ni reprise ; un commentaire sur le ticket |
| il tourne encore, ou il est redevenu vert pendant que d'autres checks tournent | rien à ce passage |
| il est redevenu vert (description corrigée), l'ancien échec reste | la PR est traitée comme verte : revue |
| un autre check ou statut est en échec, ou le check est absent | règles habituelles |
| lecture impossible (quota anonyme : 60 appels par heure) | rien pour cette PR à ce passage, avertissement |
| brouillon que `SmadjaPaul` a revu (approbation, demande de changement, revue écartée) | ni correction, ni revue, ni reprise ; les revues ne sont lues (un appel) que si le verdict autoriserait une correction ou une revue |
| PR prête (hors brouillon) que l'API Optio dit ouverte, sans conflit, sans demande de changement et verte sur la même tête | aucune correction, même si la tâche dit « failing » (état ancien) ; la revue part si elle manque ; aucun appel GitHub anonyme |
| PR prête, sans conflit ni demande de changement, que l'API Optio dit « failing » alors que GitHub ne montre rien de rouge ni en cours (check annulé puis rejoué) | traitée comme verte : aucune correction |
| brouillon passé par une revue, correction arrêtée par le quota ou une panne de pod | la correction est reprise, même avec des checks verts |
| PR prête, revue finie sur la tête actuelle, PR toujours ouverte, aucune reprise ni travail attendu | un commentaire sur le ticket, une fois par tête |
| brouillon refusé, même tête, correction finie sans résultat | nouvelle correction, 3 au plus ; ensuite un commentaire |
| PR prête avec demande de changement (API Optio), ou dernier verdict « [CHANGES REQUESTED] » de la factory ou de Paul après la revue de la tête | correction (3 au plus), aucune revue créée ni reprise ; au plafond, un commentaire |
| brouillon passé par une revue, tête changée, rien de prévu ; correction en attente d'une intervention | un commentaire |

Une réponse 200 vide de GitHub compte comme une lecture impossible. Une PR refusée par le seul périmètre donne son
commentaire sans lecture des revues, donc aussi quand `SmadjaPaul` l'a déjà revue.

Les reprises `[REPRISE …]` ne concernent que les autres dépôts, qui n'ont pas ce check. Après la correction de la
description, la revue part au passage suivant. Une PR refusée et laissée en brouillon n'est pas relue.
PR sur un chemin réservé : le merge est réservé à Paul ([optio-review.md](optio-review.md)). Après son approbation et
« Ready for review », une revue peut partir ; sa consigne lui interdit de merger ou de remettre la PR en brouillon.

## Ticket annulé (PLT-659)

Les tâches `[PLT-n] …` actives du cluster (ni finies, ni `pr_opened`, ni `needs_attention`) sont confrontées à Linear
par la requête `OptioCanceled` (30 tickets au plus). Un ticket `canceled` ou `duplicate`, annulé après la création de
la tâche, la fait annuler (`cancellations`). Ticket Done, rouvert, sans date d'annulation ou illisible : rien.
Avant, seule une PR fermée arrêtait une tâche : PLT-706 n'avait aucune PR enregistrée dans Optio.

## Vérification RUNTIME (PLT-580)

Le triage remet en Todo, sans `wip:optio`, un ticket dont la PR mergée est « Part of » ou sans ligne `Fixes`
prouvée, avec le commentaire « Reste : preuve RUNTIME ». Le dispatch ne le prend pas par la requête d'entrée
(`wip:optio`) et le refuserait de toute façon (« travail existant »). Une seconde requête Linear,
`OptioVerify`, lit les tickets Backlog ou Todo qui portent ce commentaire.

* Création : une tâche `[PLT-n] vérification RUNTIME` quand la PR citée par le commentaire (`merge à vérifier
  <url>`) est mergée (état lu par l'API Optio), sans assigné ni label `Différé`, `Attend:*`, (`Needs-operator` et critère USER : avis sans tâche, PLT-951)
  `wip:*`, et sans autre tâche active du ticket. Idempotence : aucune seconde tâche tant qu'une tâche de ce nom est
  active ou terminée depuis moins de 24 h ; un verdict par commentaire « Reste : preuve RUNTIME », donc par merge
  (PLT-956), et 3 tâches au plus par ticket. Un verdict `not_proven` ou illisible laisse une seconde tentative, pas
  de troisième ; une tâche perdue sans verdict (`failed`, `cancelled`) ne compte pas comme verdict. Elle prend une place
  d'agent, avant les tâches de code, et ne fait pas partie du plafond de 5 créations. Consigne VERIFICATION
  ([optio-intake.md](optio-intake.md)) : mesure en lecture seule, aucune PR, aucune écriture dans le cluster.
* Verdict : la tâche n'a pas d'accès à Linear. Elle termine par une ligne `OPTIO_VERIF={"verdict":…,"comment":…}`.
  Au passage suivant, le script la lit dans les journaux de la tâche terminée (`completed`, ou `needs_attention`
  faute de PR) et écrit dans Linear un commentaire `optio-dispatch, preuve RUNTIME <id8> : Preuve RUNTIME : …` (une
  fois par tâche). `proven` passe aussi le ticket à Done ; `needs_operator` pose `Needs-operator` ; `not_proven` ou
  l'absence de ligne laissent le ticket ouvert. La tâche restée en `needs_attention` est ensuite annulée.
* Vérificateur sans accès (PLT-659) : le verdict `no_access` poste `Vérificateur sans accès …`, sans `Needs-operator`
  ni Done. Le ticket reste à la voie locale jusqu'à un nouveau commentaire « Reste : preuve RUNTIME ».
  Une panne passagère est `not_proven`.
* Dépôt (PLT-659) : quand la seule ligne `Niveau:` du ticket dit `STATIC` ou `CI` (texte sans RUNTIME) et que la PR est
  dans un autre dépôt configuré du même propriétaire, la tâche tourne dans ce dépôt. Sinon elle tourne dans kube-ops.
* Pas de boucle : le triage ne remet pas en Todo un ticket dont une tâche de vérification est active ou terminée
  depuis moins de 24 h. Une requête `OptioVerify` en erreur est comptée dans `errors`, le reste du passage continue.

## Tranche suivante (PLT-642)

Une nouvelle tâche `[PLT-n] titre (tranche N)` est admise quand tout est vrai : ticket `wip:optio` à faire
(`unstarted`), sans assigné ni autre `wip:*` ; toutes les PR du ticket (tâches et pièces jointes Linear) lues mergées
sur GitHub, avec « Part of <ticket> » et une ligne « Reste : », sans `Fixes` ; toutes ses tâches terminales, sans reprise
en attente. Plafonds : 6 tâches par ticket, et moins de 2 tâches sans PR (hors quota). Lecture impossible (dépôt privé sans
`TRIAGE_GITHUB_READ_TOKEN`), plus de 10 lectures de PR par passage : aucune tâche. Pour un dépôt privé, les secrets de pod du
travail de dispatch doivent contenir ce nom, comme ceux du triage ; sans lui le journal dit `illisible sans
TRIAGE_GITHUB_READ_TOKEN` et le ticket reste en « travail existant ». Le triage retire `wip:optio` d'un
ticket qui porte déjà « Reste : preuve RUNTIME » : s'il passe avant le dispatch, remettre le label.

## Sortie

Deux lignes JSON, la dernière est le compte rendu :

```json
{"mode":"dry-run","apply":false,"tasks":[],"reviews":[],"fixes":[],"resumes":[],"verifications":[],"verdicts":[],"closures":[],"notices":[],"retries":[],"cancellations":[],"skipped":[]}
{"tickets_read":1,"created":0,"reviews":0,"fixes":0,"retried":0,"cancelled":0,"skipped":0,"errors":0,"resumed":0,"closed":0,"notices":0,"verified":0}
```

En mode `--apply`, la première ligne décrit les actions **effectuées** ; en mode essai, les actions
**prévues** (rien n'est écrit). Les actions écartées sont dans `skipped`, avec `id` et `reason`.

| Code | Signification |
|---|---|
| 0 | succès |
| 1 | erreur d'API (le compte rendu est affiché, `errors` vaut 1 ou plus) |
| 2 | usage ou configuration (variable d'environnement manquante, option inconnue) |
| 3 | un passage est déjà en cours (verrou) |

## Appels et budget de requêtes

| Destination | Appels | Authentification |
|---|---|---|
| Linear (`POST /graphql`) | 1 par passage ; 1 de plus s'il y a une clôture, un blocage ou une tâche figée ; 1 par écriture | clé Linear, en-tête |
| API Optio (`GET /api/tasks?limit=1000`) | 1 au début, puis 1 avant chaque création, reprise ou clôture | jeton, en-tête |
| API Optio (`GET /api/repos`) | 1 par passage | jeton, en-tête |
| API Optio (`GET /api/pull-requests`) | 1 par passage, 1 de plus avant les écritures | jeton, en-tête |
| API Optio (`GET /api/pull-requests/status`) | 1 par PR à reprendre ou à clore | jeton, en-tête |
| API Optio (`GET /api/tasks/:id/events`) | 1 par tâche en échec candidate et par autre tâche sans PR finie d'un ticket à faire | jeton, en-tête |
| API Optio (`POST /api/tasks`, `/retry`, `/cancel`) | 1 par action | jeton, en-tête |
| `raw.githubusercontent.com` (consignes, sélecteur) | 0 à 2 par passage | aucune, hors quota API |
| API GitHub (`GET /repos/.../pulls`) | repli seulement | aucune, lecture publique |

L'API GitHub non authentifiée est limitée à 60 requêtes par heure et par adresse IP, partagées avec le reste du
réseau : deux passages sur 59 ont échoué en HTTP 403 le 26/11. Un passage normal n'y fait plus aucun appel. Le
script n'écrit pas sur GitHub.

### Plafonds : proposition d'une source unique (PLT-981)

L'inventaire du 21/12, moins le lanceur local retiré le 22/12 (agent-harness#319), compte trois budgets
disjoints : `budget.py` (agent-harness), les plafonds de SkillOpt (agent-harness) et `scripts/optio/quota.jq` ici, qui
ne porte aucun plafond mais la seule reconnaissance d'un quota épuisé (PLT-750). Kube-ops écrit ses propres
plafonds à deux endroits : les budgets des clés Agentgateway (`budgets`, `onBudgetExceeded: Block`, dans
`k8s/applications/platform/agentgateway/resources.yaml`) et les bornes de ce dispatcher (150 requêtes par
tâche, repli à la 125e, `TURNS_REASON`).

Proposition : un seul fichier déclare les plafonds numériques (requêtes par tâche, reprises, jetons et
dollars par 24 h) et chaque consommateur le lit, sans recopie. Kube-ops garderait les budgets de ses propres
clés passerelle, lus par le générateur de leur configuration ; `quota.jq` resterait un module de
reconnaissance sans plafond. Aucune décision n'est prise ici : elle relève de `docs/decisions-active.md`
(homelab-infra).

## Tests

`tests/harness/optio-dispatch-test.sh` (hors réseau : un faux `curl` sert des fixtures locales, dans
`tests/fixtures/optio-dispatch/`). La porte joue ses trois parties en parallèle (`-test`, `-quota-test`,
`-verify-test`) ; `bash tests/harness/optio-dispatch-test.sh all` les joue toutes. Les cas couvrent : file vide, un ticket (une création en `--apply`, aucune
sans), labels `agent:opus` et `agent:claude` (abonnement Claude, `owner: workspace`), ticket assigné (aucun travail), second passage sans
doublon, PR fermée ou mergée (aucune revue, aucune correction, annulation des travaux encore actifs), nouvelle
tête de PR (nouvelle revue), tâche échouée (une reprise, puis le plafond), état de la tâche changé entre deux
lectures, erreur d'API (code de retour non nul, erreur comptée dans le compte rendu), consignes recopiées,
secret jamais dans la sortie ni dans la ligne de commande, un seul passage à la fois, la compatibilité
jq 1.6 et, pour PLT-560, les reprises de PR (plafond, tête, CI en attente), les clôtures (preuve postée, aucun
changement d'état du ticket, écriture Linear refusée), les pannes de pod et le repli GitHub. Pour PLT-573 : la consigne d'un dépôt sans merge
(« tu ne merges pas », jamais `gh pr merge`), l'absence de reprise sur une PR verte, le commentaire unique
« PR prête, merge attendu » (et son absence au passage suivant), la reprise sur CI en échec ou conflit, et le
refus de créer une tâche ou une reprise quand la consigne manque dans les instructions. Pour PLT-651 : une tâche
`running` sans activité rend sa place et son ticket reçoit un avis par tâche ; une tâche active ancienne mais vivante,
`pending`, `queued`, `provisioning`, locale ou sans date lisible garde sa place ; dix passages avec des tâches figées
ne dépassent pas places + 2 ; le dispatch n'annule ni ne relance la tâche.

## Limites acceptées

- Le script lit l'API Optio avec le jeton du travail privé : ce jeton peut aussi écrire, donc annuler.
  Seules les écritures décrites ci-dessus sont faites, et aucune autre.
- Le prompt d'une tâche de ticket contient la description du ticket : c'est une donnée, pas une consigne.
  La consigne du travail créé reste celle du dépôt, et le modèle lit le ticket comme une donnée.
- Le texte du ticket est recopié sans transformation : une consigne cachée dans la description atteint le
  modèle qui écrit le code. La règle de sécurité de la consigne de l'orchestrateur s'applique à l'agent.
- Une revue nommée avec la tête de PR (`[REVUE PR-N <sha8>]`) : une nouvelle tête est relue, une PR jamais
  relue ne l'est pas.

## Retour arrière

Ne pas utiliser `--apply` : le script n'écrit rien. Désactiver le travail planifié et le secret privé
`LINEAR_INTAKE_KEY`. Revenir sur le script : revert du commit. Le script de sélection et le script
d'orchestration sont indépendants : le premier peut rester en place.

## Preuve

Preuve STATIC : script et tests relus, `shellcheck` propre, test `bash tests/harness/optio-dispatch-test.sh`
vert. Aucun appel réseau, aucun accès cluster, aucun travail Optio créé par cette preuve.

## Coupe-circuit et vérification sur Pi (PLT-691, PLT-684)

- `--pi-breaker-dir DIR` : dossier de `pi-breaker.sh`, de sa politique et de `pi-breaker-lifts.json` (défaut :
  dossier du script, sinon `main`). Les dépôts suspendus quittent l'admission Pi du passage ; le champ
  `pi_breaker` du compte rendu les liste. Détail : [optio-pi-breaker.md](optio-pi-breaker.md).
- Une vérification RUNTIME dont la PR est celle d'un dépôt admis sur Pi (et non suspendu) devient une tâche Pi
  dans ce dépôt, `role: post-merge-verifier`, première ligne du prompt `Rôle Pi : post-merge-verifier (lecture
  seule)`. Seulement si `pi.roles` de la release contient `post-merge-verifier` (absent aujourd'hui : la vérification
  reste sur Claude Code) et si la PR est du même propriétaire que le dépôt principal. RUNTIME non prouvé.

## Natif d'abord (17/12/2026)

- Un `error_max_turns` est relancé une fois ; au second, le ticket est à découper. Il ne compte plus dans le
  breaker Pi : sorte neutre `budget`.
- La reprise native d'Optio (`autoResume`) couvre tous les dépôts de `pi-release.json` par défaut
  (`OPTIO_NATIVE_RESUME_REPOS`), et depuis PLT-915 les tâches Claude Code de ticket des dépôts qui n'en font
  pas partie (jamais celle du dépôt principal). Le plafond de tours se règle dans Optio (`maxTurnsCoding`,
  réglage du dépôt).
