# Alertes du pipeline Orilue (PLT-1013)

Règles : `k8s/applications/platform/orilue/alerts.yaml`. Source : kube-state-metrics du cluster `homelab`. Sévérité `warning` : visibles dans Prometheus et Alertmanager, pas notifiées sur ntfy (routage de `alert-runbooks.md`).

Les deux alertes se taisent tant que le CronJob `orilue-pipeline` est suspendu.

## Diagnostic

Lecture seule :

```bash
bash scripts/kubectl-ro.sh get cronjob orilue-pipeline -n orilue
bash scripts/kubectl-ro.sh get jobs,pods -n orilue
bash scripts/kubectl-ro.sh logs -n orilue job/<job_name>
bash scripts/kubectl-ro.sh events -n orilue
```

## OriluePipelineStale

- **Signal** : CronJob non suspendu depuis 26 h, et dernier succès plus vieux que 26 h, ou aucun succès alors que le CronJob existe depuis plus de 26 h.
- **Première vérification** : `lastScheduleTime` et `lastSuccessfulTime` du CronJob, puis le dernier Job et ses événements.
- **Action** : corriger la cause dans Git. Un Job absent vient souvent du planning, des quotas ou d'un Pod qui ne démarre pas (Secret `orilue-db`).

## OriluePipelineJobFailed

- **Signal** : un Job `orilue-pipeline-*` est en échec et a démarré après le dernier succès.
- **Première vérification** : journaux du Job. `extract.sql` s'arrête à la première erreur : dérive de schéma, droit manquant, délai `statement_timeout` ou `lock_timeout`, base ou réseau indisponible.
- **Action** : corriger dans Git. L'alerte s'éteint au succès suivant.

## Qui est extrait (SparkyFitness, Vikunja)

- Le compte actif **dans l'application**. Un compte désactivé dans Authentik seulement sort encore : pour l'arrêter, le désactiver aussi dans l'application (SparkyFitness : bannir ; Vikunja : désactiver).
- Une tâche Vikunja partagée appartient à son **créateur**, jamais aux personnes assignées ni aux membres du projet.
- `sujet en double` : un sujet Authentik déjà chargé est porté par deux comptes. Rien n'est effacé ; corriger le compte dans l'application.

## Base source recréée

- **Signal** : Job en échec avec `base source <nom> recreee`. La source a été recréée ou restaurée dans une autre base ; rien n'est effacé dans `orilue` (PLT-1181).
- **Avant toute reprise** : copier la table `landing` de cette source ; ses identifiants peuvent être réutilisés par la nouvelle base.
- **Reprise** : seulement après cette copie, supprimer la ligne de cette source dans `landing.source_state`. Le prochain passage retient la nouvelle identité. C'est une écriture en base : accord de Paul.

## Limites

- **Fraîcheur par source non couverte** : un Job réussi qui lit une source muette ne déclenche rien. `mart.source_freshness` vit dans la base, qu'aucune métrique ne lit.
- Après une réactivation, `OriluePipelineStale` attend 26 h. `OriluePipelineJobFailed` n'attend pas.
- Un Job manuel lancé pendant la suspension n'alerte pas ici (l'alerte générique `KubeJobFailed` reste).
- Si kube-state-metrics ne répond plus, ces règles se taisent.
