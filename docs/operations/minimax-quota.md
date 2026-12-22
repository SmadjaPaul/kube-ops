# Quota MiniMax Token Plan (PLT-949)

Toute la Factory partage une clé MiniMax. `json_exporter` (namespace `agentgateway`) lit l'API officielle `GET https://api.minimax.io/backend/account/token_plan/remains_percent` chaque minute avec cette clé (fichier monté du Secret `agentgateway-runtime`, jamais affichée) et expose l'état des deux fenêtres.

| Métrique | Sens |
|---|---|
| `minimax_quota_status{window,model}` | 1 actif, 2 épuisé, 3 sans limite |
| `minimax_quota_end_time_ms` | heure de reset (epoch en ms) |
| `minimax_quota_remains_time_ms` | temps restant avant le reset (ms) |
| `minimax_quota_usage_info{window,model,used_percent,total_percent}` | valeur 1 ; le pourcentage est l'étiquette `used_percent` (chaîne `8%`, non numérique côté API) |
| `minimax_quota_api_status_code` | `base_resp.status_code` : 0 ok, 1016 clé invalide, 1003 refus |

`window` vaut `5h` ou `weekly`. Pour lire l'heure d'un reset : `minimax_quota_end_time_ms / 1000` dans Grafana (unité date) ou le panneau « MiniMax windows » du tableau de bord Factory Optio.

Alertes (`k8s/infrastructure/monitoring/prometheus-stack/minimax-quota-rules.yaml`) : `MiniMaxQuotaWindowExhausted`, `MiniMaxQuotaWeeklyHigh` (80 % ou plus, test par regex sur l'étiquette), `MiniMaxQuotaExporterDown`. Conduite à tenir : [alert-runbooks.md](alert-runbooks.md).

Un 429 `Token Plan usage limit has been reached (2067)` côté passerelle ne dit pas quelle fenêtre est atteinte : le statut 2 de la fenêtre concernée le dit, et `end_time` donne son retour.

Consommateur (PLT-950) : `scripts/optio/dispatch.sh` lit `status`, `end_time_ms`, `used_percent` (modèle `general`) et `api_status_code` en tête de passage ; une fenêtre épuisée arrête les lancements jusqu'au reset, les paliers réduisent les places (PLT-993), une mesure absente ou périmée remet la garde par échecs et laisse une tâche au plus ([optio-dispatch.md](optio-dispatch.md)).
