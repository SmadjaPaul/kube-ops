# Supervision et alerte

Retour à la [page d'entrée](../golden-paths.md). Niveaux, routage et runbooks : [alert-runbooks](../operations/alert-runbooks.md).

## Choisir

| Besoin | À écrire |
|---|---|
| L'app redémarre ou n'est pas prête | rien : règles génériques kube-prometheus-stack ; le dire dans `exceptions.observability` de `app-test.yaml` |
| L'app expose `/metrics` | `ServiceMonitor` + règle |
| Seule une URL est observable | sonde dans `k8s/infrastructure/monitoring/blackbox` |
| Tâche planifiée qui échoue ou vieillit | règle sur les métriques kube-state-metrics |

OKE : pas de Prometheus Operator ; preuve par Grafana Cloud (`just verify-delivery oracle-a1 <app>`).

## Fichiers

1. `alerts.yaml` dans le dossier de l'app, listé dans sa `kustomization.yaml`. Règle de plateforme : `k8s/infrastructure/monitoring/prometheus-stack/<sujet>-rules.yaml`.
2. Obligatoire : label `release: kube-prometheus-stack` (sinon la règle n'est pas évaluée) ; par alerte `severity`, `automation` (`reflex`, `investigate`, `runbook:<nom>`, `human` ; une alerte de sauvegarde reste `human`) et `runbook_url`.
3. Runbook : une section Signal, Première vérification, Action, à l'ancre visée.
4. `ServiceMonitor` : même label `release` ; la politique Cilium de l'app admet Prometheus (namespace `monitoring`) sur le port des métriques.

## Qui est prévenu

- `critical` : ntfy (téléphone). Exceptions dans alert-runbooks.
- `warning` : digest Grafana Cloud toutes les 12 h. Ne pas ajouter de route Alertmanager.
- `info` : pas de notification.

Une alerte sans action possible est retirée ou passe en `info`.

## Exemple, test, preuve

- Exemple : `k8s/applications/platform/orilue/alerts.yaml`, son [runbook](../operations/orilue-pipeline-alerts.md) et le test `tests/harness/orilue-pipeline-alerts-promtool-test.sh`.
- Test : `bash tests/harness/prometheus-rule-contract-test.sh` et `mise run check`. Pour une expression non triviale, ajouter un test promtool sur le même modèle : une série qui déclenche, une qui ne déclenche pas.
- Preuve : `just app-test <app> <ns> --phase runtime` (check `observability`, cible `up`), puis la règle présente dans l'API des règles de Prometheus (lecture par `scripts/kubectl-ro.sh get --raw`). « Argo Healthy » ne prouve pas que la règle est chargée.
- Retour arrière : revert de la PR.
