# Optio : coupe-circuit de l'admission Pi (PLT-691)

`scripts/optio/pi-breaker.sh` suspend l'admission Pi d'un dépôt sur des critères objectifs, sans modèle. Il ne
fait qu'ôter des dépôts de l'admission, jamais en ajouter. Aucun appelant n'existe encore : `dispatch.sh` ne
l'appelle pas, la fusion est donc sans effet.

Tests : `tests/harness/optio-pi-breaker-test.sh` (hors réseau, joué par `v1-contract`).

## Politique et état : deux sources séparées

| Source | Contenu | Écrit par |
|---|---|---|
| `scripts/optio/pi-release.json` (`pi.admit`) | dépôts admissibles sur Pi | PR sur chemin réservé, merge de Paul |
| `scripts/optio/pi-breaker-policy.json` | sortes d'événements et seuils | PR sur chemin réservé, merge de Paul |
| ConfigMap `pi-breaker-state`, namespace `optio-guard` (à créer) | suspensions en cours | le CronJob `pi-breaker` seul |
| ConfigMap `pi-breaker-lifts`, namespace `optio-guard` (à créer) | levées | Paul seul (aucun compte de service) |

`optio-guard` ne contient aucun compte de service d'Optio : le Role `optio-pod-manager` du chart Optio
(`configmaps` `create`/`delete` dans `optio`) n'y donne aucun droit.

Admission effective : `pi.admit` moins les dépôts suspendus (`pi-breaker.sh filter`). Une suspension ne
modifie aucun fichier Git.

## Règles

| Règle | Déclencheur (politique livrée) |
|---|---|
| immédiate | une `security_violation`, un `quota_unrecognized` ou une `quality_regression` |
| de suite | 2 échecs fonctionnels (`no_pr`, `functional_failure`) de suite |
| fenêtre | 5 échecs fonctionnels parmi les 10 derniers événements non neutres |

Les sortes neutres (`quota` reconnu par la garde, `infra`, `cancelled`) ne comptent ni comme échec ni comme
succès. Un `success` ne compte que s'il vient d'une source de `success_sources` (`pi-merge`, `owner-merge` :
merge prouvé) ; un succès déclaré ailleurs est ignoré et ne coupe pas une série. Une exécution est le
couple (`task_id`, `finished_at`) : une reprise sous le même `task_id` finit à une autre date et compte de
nouveau ; deux sortes fonctionnelles d'une même exécution (`no_pr` et `functional_failure`) font un seul
échec. Une exécution déclarée à la fois en échec et en succès garde l'échec : le succès est écarté. Les événements sont ordonnés par `finished_at`, puis par tâche.
Chaque événement porte une `source` textuelle. `observed_at` est la date du premier constat : stable d'un
passage à l'autre, jamais antérieure à `finished_at`, obligatoire quand le constat est tardif.

## Levée : Paul seul

Une suspension ne tombe que par une levée valide : login dans `lift_by`, date postérieure au début de la
suspension et non future. Après une levée, seuls les événements finis ou constatés après elle comptent
(`observed_at`, à défaut `finished_at`) : une violation découverte après la levée suspend de nouveau. Effacer l'état ne
lève rien : la suspension est recalculée depuis les événements postérieurs à la dernière levée. Une levée
écrite par un autre login est ignorée.

Le script vérifie le login déclaré. La barrière réelle est l'écriture : aucun compte de service n'écrit
`pi-breaker-lifts` dans `optio-guard`, et les pods de worker n'ont aucun accès à l'API Kubernetes. Un faux
événement ne peut que suspendre, jamais lever.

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
| `success` | PR de la tâche mergée |

## Points ouverts avant câblage (relecture de #2238, PLT-691)

- Preuve de C2 à faire au câblage : `kubectl auth can-i --as=system:serviceaccount:optio:optio create
  configmaps -n optio-guard` rend `no`, comme pour chaque compte de service d'`optio`.
- C3 : `dispatch.sh` tourne dans un pod d'agent sans accès à l'API Kubernetes ; il n'écrit donc jamais l'état.
  Le CronJob `pi-breaker` calcule et écrit. Le canal par lequel le dispatcher lit l'admission effective reste à
  décider.
- La réservation de `scripts/optio/` par `pr-scope-check` ne vaut que pour les PR de la factory. Une PR
  d'agent local peut changer la politique ; seul le merge de Paul la retient.
- État effacé avec historique purgé : `--state` obligatoire ferme le cas « état absent » ; la durabilité
  de l'état vient du stockage : `pi-breaker-state` n'est modifiable que par le CronJob `pi-breaker`
  (`patch`, jamais `delete`).

## Câblage (PR suivante, chemins réservés)

1. Namespace `optio-guard`, ServiceAccount `pi-breaker`, Role limité à `get` et `patch` sur
   `pi-breaker-state` et `get` sur `pi-breaker-lifts` (`resourceNames`). Aucun autre compte de service.
2. CronJob `pi-breaker` dans `optio-guard` : construit les événements depuis l'API Optio (jeton en lecture),
   appelle `evaluate`, puis écrit le nouvel état. Code 2 : état inchangé, et admission vide pour ce passage.
3. Le dispatcher réduit `pi_admissions` par l'admission effective, par un canal à décider (C3). Sans
   lecture valide, Pi est désactivé pour le passage (`disable_pi`).
4. Signaler chaque nouvelle suspension sur le ticket Linear de la tâche fautive.

## Gestes de Paul

- Merger les PR de politique et de câblage (chemins réservés).
- Lever une suspension, après examen :

```bash
kubectl -n optio-guard patch configmap pi-breaker-lifts --type merge -p "$(jq -cn \
  --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{data: {"lifts.json": ({schema: 1, lifts: [{repo: "kube-ops", at: $at, by: "SmadjaPaul"}]} | tojson)}}')"
```

Ce geste remplace la liste des levées : garder les entrées encore utiles.
