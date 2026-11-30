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
| ConfigMap `optio-pi-breaker` (à créer) | suspensions en cours | le dispatcher seul |
| ConfigMap `optio-pi-breaker-lifts` (à créer) | levées | Paul seul (aucun compte de service) |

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
merge prouvé) ; un succès déclaré ailleurs est ignoré et ne coupe pas une série. Une tâche compte une seule
fois comme échec fonctionnel (`no_pr` et `functional_failure` de la même tâche : un échec). Les événements
sont ordonnés par `finished_at`, puis par tâche.

## Levée : Paul seul

Une suspension ne tombe que par une levée valide : login dans `lift_by`, date postérieure au début de la
suspension et non future. Après une levée, seuls les événements finis ou constatés après elle comptent
(`observed_at`, à défaut `finished_at`) : une violation découverte après la levée suspend de nouveau. Effacer l'état ne
lève rien : la suspension est recalculée depuis les événements postérieurs à la dernière levée. Une levée
écrite par un autre login est ignorée.

Le script vérifie le login déclaré. La barrière réelle est l'écriture : aucun compte de service n'écrit
`optio-pi-breaker-lifts`, et les pods de worker n'ont aucun accès à l'API Kubernetes. Un faux événement ne
peut que suspendre, jamais lever.

## Échec fermé

Fichier illisible, état absent, sorte d'événement inconnue, horodatage non UTC, politique incohérente
(sortes non disjointes, seuil nul) : code 2 et aucun état. `filter` écrit alors `[]` : aucun dépôt admis sur
Pi pour ce passage. `--state` est obligatoire pour `evaluate` comme pour `filter` : un état perdu ne vaut
jamais « aucune suspension ». L'initialisation est un geste explicite : `{"schema":1,"suspended":{}}`.

Le test fige la politique livrée en entier : changer un seuil ou une sorte exige de changer le test.

## Événements : sources que le worker n'écrit pas

| Sorte | Source |
|---|---|
| `security_violation` | refus de la garde Pi (journal d'audit, PLT-678), `"security": true` de `pi-merge.sh`, secret détecté par `security-scan`, poussée refusée sur `main` |
| `quota_unrecognized` | tâche Pi en échec 429 que la garde quota n'a pas reconnue (PLT-680) |
| `quality_regression` | rapport de la factory après 10 tâches (jetons ou critères de qualité, PLT-639) |
| `no_pr` | tâche Pi terminée sans PR, hors quota |
| `functional_failure` | `error_max_turns`, corrections épuisées |
| `success` | PR de la tâche mergée |

## Points ouverts avant câblage (relecture de #2238, PLT-691)

- Levée falsifiable : le Role `optio-pod-manager` du chart Optio donne `configmaps` `create`/`delete` dans
  `optio`. Les ConfigMaps doivent vivre dans un namespace sans compte de service Optio, par exemple
  `optio-guard`. Preuve : `kubectl auth can-i --as=system:serviceaccount:optio:optio create configmaps -n
  optio-guard` rend `no`.
- Exécutant : `dispatch.sh` tourne dans un pod d'agent sans accès à l'API Kubernetes. Le calcul et l'écriture
  de l'état reviennent à un CronJob dédié hors pod d'agent, dans `optio-guard`. Le canal de lecture par le
  dispatcher reste à décider.
- La réservation de `scripts/optio/` par `pr-scope-check` ne vaut que pour les PR de la factory. Une PR
  d'agent local peut changer la politique ; seul le merge de Paul la retient.
- État effacé avec historique purgé : `--state` obligatoire ferme le cas « état absent » ; la durabilité
  de l'état reste à fournir par le stockage (ConfigMap que le dispatcher ne peut pas supprimer).

## Câblage (PR suivante, chemins réservés)

1. RBAC : rôle du dispatcher limité à `get` et `patch` sur `optio-pi-breaker` (`resourceNames`), `get` sur
   `optio-pi-breaker-lifts`. Aucun autre compte de service.
2. `dispatch.sh` : construire les événements depuis l'API Optio, appeler `evaluate`, écrire le nouvel état,
   puis réduire `pi_admissions` par `filter`. Code 2 : Pi désactivé pour le passage (`disable_pi`), état
   inchangé.
3. Signaler chaque nouvelle suspension sur le ticket Linear de la tâche fautive.

## Gestes de Paul

- Merger les PR de politique et de câblage (chemins réservés).
- Lever une suspension, après examen :

```bash
kubectl -n optio patch configmap optio-pi-breaker-lifts --type merge -p "$(jq -cn \
  --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{data: {"lifts.json": ({schema: 1, lifts: [{repo: "kube-ops", at: $at, by: "SmadjaPaul"}]} | tojson)}}')"
```

Ce geste remplace la liste des levées : garder les entrées encore utiles.
