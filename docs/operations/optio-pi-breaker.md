# Optio : coupe-circuit de l'admission Pi (PLT-691)

`scripts/optio/pi-breaker.sh` suspend l'admission Pi d'un dépôt sur des critères objectifs, sans modèle. Il ne
fait qu'ôter des dépôts de l'admission, jamais en ajouter. `dispatch.sh` l'appelle à chaque passage (décision C3 ci-dessous).

Tests : `tests/harness/optio-pi-breaker-test.sh` (hors réseau, joué par `v1-contract`).

## Politique et état : deux sources séparées

| Source | Contenu | Écrit par |
|---|---|---|
| `scripts/optio/pi-release.json` (`pi.admit`) | dépôts admissibles sur Pi | PR sur chemin réservé, merge de Paul |
| `scripts/optio/pi-breaker-policy.json` | sortes d'événements et seuils | PR sur chemin réservé, merge de Paul |
| `scripts/optio/pi-breaker-lifts.json` | levées de Paul (`{"schema":1,"lifts":[{repo,at,by}]}`) | PR sur chemin réservé, merge de Paul |
| état des suspensions | aucun : recalculé à chaque passage de `dispatch.sh` | personne |

Admission effective : `pi.admit` moins les dépôts suspendus (`pi-breaker.sh filter`). Une suspension ne
modifie aucun fichier Git.

## Règles

| Règle | Déclencheur (politique livrée) |
|---|---|
| immédiate | une `security_violation`, un `quota_unrecognized` ou une `quality_regression` |
| de suite | 2 échecs fonctionnels (`no_pr`, `functional_failure`) de suite |
| fenêtre | 5 échecs fonctionnels parmi les 10 derniers événements non neutres |

Borne d'âge (`max_age_days`, 7 jours, PLT-958) : les règles de suite et de fenêtre ignorent une tâche finie (`finished_at`)
plus de 7 jours avant le passage, même constatée tard. Une sorte immédiate compte quel que soit son âge. Cause : le
21/12, deux échecs du 28/11 ont suspendu terraform-provider-aiostreams sans tâche récente. Sans le champ, aucune borne.

Les sortes neutres (`quota` reconnu par la garde, `infra`, `cancelled`, `admission_rejected`) ne comptent ni comme échec ni comme
succès. Un `success` ne compte que s'il vient d'une source de `success_sources` (`pi-merge`, `owner-merge` :
merge prouvé) ; un succès déclaré ailleurs est ignoré et ne coupe pas une série. Une exécution est le
couple (`task_id`, `finished_at`) : une reprise sous le même `task_id` finit à une autre date et compte de
nouveau ; deux sortes fonctionnelles d'une même exécution (`no_pr` et `functional_failure`) font un seul
échec. Une exécution déclarée à la fois en échec et en succès garde l'échec : le succès est écarté. Les événements sont ordonnés par `finished_at`, puis par tâche.
Chaque événement porte une `source` textuelle. `observed_at` est la date du premier constat : stable d'un
passage à l'autre, jamais antérieure à `finished_at`, obligatoire quand le constat est tardif.

## Levée : Paul seul

Une suspension due à une sorte immédiate ne tombe que par une levée valide ; une suspension « de suite » ou
« fenêtre » tombe aussi d'elle-même quand ses échecs dépassent la borne d'âge (7 jours, voir Règles). Levée valide : login dans `lift_by`, date postérieure au début de la
suspension et non future. Après une levée, seuls les événements finis ou constatés après elle comptent
(`observed_at`, à défaut `finished_at`) : une violation découverte après la levée suspend de nouveau. Effacer l'état ne
lève rien : la suspension est recalculée depuis les événements postérieurs à la dernière levée. Une levée
écrite par un autre login est ignorée.

Le script vérifie le login déclaré. La barrière réelle est le merge : `pi-breaker-lifts.json` est sous
`scripts/optio/`, chemin réservé, et seul Paul merge ; les pods de worker n'ont aucun accès à l'API Kubernetes.
Un faux événement ne peut que suspendre, jamais lever.

## Échec fermé

Fichier illisible, état absent, sorte d'événement inconnue, horodatage non UTC, dépôt, date, tâche,
source ou login avec un saut de ligne ou un caractère de contrôle, politique incohérente
(sortes non disjointes, seuil nul) : code 2 et aucun état. `filter` écrit alors `[]` : aucun dépôt admis sur
Pi pour ce passage. `--state` est obligatoire pour `evaluate` comme pour `filter` : un état perdu ne vaut
jamais « aucune suspension ». L'initialisation est un geste explicite : `{"schema":1,"suspended":{}}`.

Le test fige la politique livrée en entier : changer un seuil ou une sorte exige de changer le test.

## Événements : sources que le worker n'écrit pas

| Sorte | Source |
|---|---|
| `security_violation` | refus de la garde Pi (journal d'audit, PLT-678), `"security": true` de `pi-merge.sh`, secret détecté par `security-scan`, poussée refusée sur `main` |
| `quota_unrecognized` | tâche Pi en échec 429 que la garde quota n'a pas reconnue : la cause `rate_limited: gateway 429` est reconnue (PLT-680), un 429 sans cette cause reste inconnu |
| `quality_regression` | rapport de la factory après 10 tâches (jetons ou critères de qualité, PLT-639) |
| `no_pr` | tâche Pi terminée sans PR, hors quota |
| `functional_failure` | `error_max_turns`, corrections épuisées |
| `admission_rejected` | Rejet historique du lanceur Pi approuvé par Paul dans `pi-breaker-policy.json` |
| `success` | PR de la tâche mergée |

## Régulation du passage (PLT-993)

`pi-breaker.sh throttle --signals FILE` réduit les lancements selon les quotas, les budgets et la file de revue. Ses seuils
sont la section `throttle` de la politique, indépendante des suspensions : une section invalide ne suspend aucun dépôt.
Règles et comportement sans mesure : [optio-dispatch.md](optio-dispatch.md#régulation-par-les-métriques-plt-993).

## Décision C3 : le dispatcher recalcule, sans état ni compte de service

`dispatch.sh` tourne dans un travail Optio sans accès à l'API Kubernetes et sans jeton GitHub d'écriture. Un
CronJob, un ConfigMap `optio-guard` et un canal de lecture seraient une infrastructure de plus pour un état
que le script sait recalculer (`evaluate` part d'un état vide : la suspension vient des événements postérieurs
à la dernière levée). Choix : aucune ressource Kubernetes.

1. À chaque passage, après la lecture de `/api/tasks`, `apply_pi_breaker` construit les événements des tâches
   Pi des dépôts de `pi.admit` : `failed` donne `quota` (cause `rate_limited: gateway 429`), `quota_unrecognized`
   (autre 429), `infra` (pod), `no_pr`, `admission_rejected` si la politique adjugée le permet, sinon
   `functional_failure` ; `needs_attention` compte comme
   `functional_failure` ; `completed` avec PR donne `success` de source `optio-merged` seulement si Optio lit la PR
   « mergée » (`/api/pull-requests/status`, 20 lectures au plus par passage ; sinon aucun succès) ; un
   échec dont la date manque est ignoré. La cause `rate_limited: gateway 429` est lue dans le stderr du worker,
   non fiable : un worker peut classer son échec en `quota` neutre (limite connue, partagée avec la garde de quota).
2. `pi-breaker.sh evaluate` (état vide, politique et levées du dépôt) puis `filter` : les dépôts suspendus
   quittent `pi_admissions` pour ce passage ; leurs nouvelles tâches restent sur Claude Code. L'admission de
   `pi-release.json` n'est jamais modifiée, et la réservation de merge (`pi_admit_json`) reste appliquée.
3. Échec fermé : script, politique ou levées illisibles, événements invalides, code 2 : `disable_pi` (Pi
   désactivé pour le passage, erreur comptée, code de retour 1).
4. Sortie : le champ `pi_breaker` du compte rendu liste les dépôts suspendus (règle, raison, tâches).
5. Les fichiers viennent du dossier du script, sinon de `main` (comme `select-actions.sh`) ; `--pi-breaker-dir`
   les remplace (tests).

Limites connues : la suspension ne vit que tant que les tâches fautives restent dans les 1000 dernières tâches
lues d'Optio ; les événements `security_violation` (décision de `pi-merge.sh`) et `quality_regression` (rapport
de la factory) n'ont pas encore de source durable, donc ne suspendent pas aujourd'hui ; la décision de
`pi-merge.sh` n'est suspensive que le temps du passage (`breaker_suspended`). Signaler une suspension sur
Linear reste à faire.

Écart accepté par Paul le 15/12/2026 (homelab-infra D-2026-12-15-01) : `security_violation` et `quality_regression` ne suspendent pas tant qu’ils n’ont pas de source durable.

## Gestes de Paul

- Merger les PR de politique et de câblage (chemins réservés).
- Pour les deux tâches historiques agent-harness de PLT-691, vérifier la référence du credential Pi privé
  et son rattachement au propriétaire via la procédure d'[admission Pi](optio-dispatch.md#admission-et-observation-runtime).
  Valider l'adjudication par la PR de politique réservée. Les événements Optio montrent la création
  du worktree, puis l'arrêt du lanceur avant l'exécution du modèle. La politique identifie chaque tâche
  par dépôt, UUID et date de création. Le dispatcher exige l'état `failed`, l'absence de PR, le code 78
  et le motif historique exact. Le passage naturel suivant recalcule la suspension avec les autres
  événements. Observer le champ `pi_breaker` et qualifier l'injection sur une tâche réelle. Conserver
  les deux tâches dans l'historique sans les relancer. Si l'adjudication doit être annulée, Paul revert
  la PR de politique. Le prochain passage recalcule la suspension à partir des événements disponibles.
- Lever une suspension, après examen : une PR sur `scripts/optio/pi-breaker-lifts.json`, que Paul merge :

```json
{"schema": 1, "lifts": [{"repo": "agent-harness", "at": "2026-12-01T10:00:00Z", "by": "SmadjaPaul"}]}
```

Garder les entrées encore utiles. La date `at` ne peut pas être future ; seuls les événements postérieurs
comptent ensuite.
