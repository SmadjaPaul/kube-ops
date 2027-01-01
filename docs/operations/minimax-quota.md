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

## Réserve pour `factory-review`

Une seule clé sert aux agents Optio et à la porte `factory-review`. Quota vide, la porte ne rend aucun verdict, donc aucune PR n'est fusionnée. Le dispatch arrête ses lancements avant : dès 70 % de la fenêtre de 5 h ou 75 % de la semaine. Les seuils sont les paliers `throttle.minimax` de `scripts/optio/pi-breaker-policy.json`.

- **5 h : 20 % visés, sans garantie.** Une tâche consomme environ 10 % en moyenne (trois tâches ont vidé 31 % le 21/12) ; une tâche longue peut dépasser cette moyenne. Avec un arrêt à 70 % et une seule tâche en vol, l'usage attendu est de 80 %. Des tâches lancées avant 60 % peuvent encore tourner à 70 % : à deux ou trois en vol, l'usage peut atteindre 90 à 100 %. Le poids de la porte sur cette fenêtre n'est pas mesuré : NOT_PROVEN.
- **Semaine : 25 % moins les tâches en vol.** Le quota ne compte pas tous les jetons au même poids. Ajustement du pourcentage hebdomadaire sur les jetons par modèle, du 21 au 26/12 (R² ≥ 0,97) : un million de jetons M4 pèse environ 8 % en entrée hors cache et 30 % en sortie ; l'entrée M4 en cache, M3, Flash et DeepSeek pèsent peu (moins de 1,5 % par million). La porte lit du M4 presque sans cache : environ 10 % par million, soit 68 à 83 % des deux fenêtres étudiées. Le dispatch ne la freine pas.
- **Porte : 5 000 000 de jetons par 24 h glissantes** (2 000 000 jusqu'au 01/01/2027 : atteint à 20:45 UTC, cinq PR relues et vertes sans verdict, cause `rate_limited` lue sur leurs marques d'essai ; une tête ne perd aucun essai, mais la porte se tait jusqu'au retour de la fenêtre) (budget `review-gate-daily-tokens`, PLT-1078). Le relecteur est DeepSeek-Flash (D-2026-12-28-07) : moins de 1,5 % de la semaine par million, soit 3 % par jour au plus, contre 7 % avec l'ancien plafond de 700 000 calibré pour M4. Mesure du 01/01/2027 (Grafana Cloud, `api_key:agentgateway_tokens:increase1d`) : la clé `review-gate` a consommé 0,65 à 1,36 million par 24 h pendant trois jours, soit 17 revues de 45 000 jetons environ sur les PR de kube-ops (16 de SmadjaPaul, 1 de Renovate) ; Rakazo 0,21 million. Le plafond de 700 000 bloquait donc la porte chaque jour, et Renovate n'est pas la cause principale. Le contrôle se fait avant l'appel et le débit après : la dernière revue peut dépasser. Au-delà, la porte ne rend aucun verdict jusqu'au retour de la fenêtre ; ce refus n'est pas compté comme un essai. Ce budget limite la porte et ne réserve rien aux autres clés.
- **Tâche en cours** : jamais arrêtée. Elle finit et peut entamer la réserve si elle dépasse 10 %.
- **Mesure absente ou périmée** : une tâche au plus, comme avant. La réserve n'est alors pas garantie.
- **Retour du quota** : les lancements reprennent au premier passage après le reset.

Limites : seul le dispatch s'arrête. Le triage, les travaux planifiés et la reprise native d'Optio peuvent encore prendre la réserve. La passerelle ne sait pas la garantir : ses budgets sont en jetons et par clé, sans part réservée, alors que MiniMax compte en pourcentage.

Qui consomme (Prometheus du homelab). Vers Grafana Cloud, seul le total par clé sur 24 h glissantes est configuré : `api_key:agentgateway_tokens:increase1d` (réception à vérifier après la fusion, PLT-1115). Le détail par modèle et les fenêtres MiniMax restent locaux.

```promql
# Jetons par client sur 24 h
sort_desc(sum by (api_key) (increase(agentgateway_gen_ai_client_token_usage_sum{gen_ai_token_type=~"input|output"}[24h])))
# Jetons par client et par modèle sur une fenêtre de 5 h : évaluer à l'heure du reset
sort_desc(sum by (api_key, gen_ai_request_model) (increase(agentgateway_gen_ai_client_token_usage_sum{gen_ai_token_type=~"input|output"}[5h])))
# Pourcentage utilisé des deux fenêtres
max by (window, used_percent) (minimax_quota_usage_info{model="general"})
```

Retour arrière : revert de la PR ; le dispatch suivant relit la politique.

## Retrait de MiniMax-M3 (PLT-1101, D-2026-12-29-04)

MiniMax-M3 quitte l'abonnement le 27/01/2027 (date du ticket ; la page publique des prix classe M3 en « Legacy Models » sans date). `text/strong`, `text/research` et `personal/rakazo-minimax` pointent DeepSeek-Flash, servi par le même abonnement et la même clé. `text/strongest` et `code/strong` restent sur M4 : escalades explicites. Effet sur le quota : DeepSeek pèse peu (moins de 1,5 % de la semaine par million de jetons) contre environ 8 % (entrée hors cache) et 30 % (sortie) pour M4. Le relecteur reste DeepSeek-Flash, même pour un auteur DeepSeek-Flash (D-2026-12-28-07). DeepSeek-Flash sur `/anthropic/v1/messages` : NOT_PROVEN.
