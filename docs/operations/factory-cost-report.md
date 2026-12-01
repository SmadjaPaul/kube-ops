# Coût par livraison de la factory (PLT-637, PLT-603)

`scripts/factory-cost-report.sh` rend, avec les mêmes règles chaque jour ou chaque semaine, un rapport
comparable du coût de la factory. Il relit la liste des tâches de l'API Optio (`GET /api/tasks?limit=200`,
comme `scripts/optio/factory-report.sh`) : lecture seule, sans modèle, sans nouveau service.

```bash
bash scripts/factory-cost-report.sh --hours 168             # semaine (défaut)
bash scripts/factory-cost-report.sh --hours 24 --requests   # jour, avec les requêtes lues dans les journaux
bash scripts/factory-cost-report.sh --input tasks.json      # relecture locale
```

Variables : `OPTIO_API_TOKEN`, `OPTIO_API_URL`, `OPTIO_WORKSPACE_ID` (identiques à `factory-report.sh`). À lancer
par le même travail planifié Optio que le bilan hebdomadaire (`factory-report.sh --weekly`, PLT-642) ; la
sortie se colle dans le compte rendu.

## Ce que le rapport sépare

| Unité | Source | Règle |
|---|---|---|
| Jetons | `inputTokens` + `outputTokens` (cache lu à part) | « inconnu » si absent (Claude Code : souvent null) |
| Requêtes | `--requests` : `num_turns` du journal | « inconnu » sans journal (Pi : jamais écrit) |
| Coût imputé | `costUsd` d'Optio (tarif passerelle) | pas une facture ; 0 chez Pi = non mesuré |
| Dépense réelle | aucune | à lire chez le fournisseur ; le rapport le dit |

Pi et Claude Code sont deux lignes (`agentType`). Les tableaux donnent : jetons, requêtes et coût par PR
mergée ; la part du coût imputé sans PR mergée ; puis la répartition de cette part par classe, dans cet
classes exclusives (vérification annulée, vérification sans merge, conflit de PR, CI en échec, PR fermée sans
merge, quota 429, autre), triées par coût décroissant ; une classe sans tâche n'apparaît pas. Une somme partielle
est marquée « ≥ X (n inconnues) » et ses ratios par PR valent « inconnu » ; 0 $ avec des jetons (Pi) vaut inconnu.

## Limites

- La liste est bornée à 200 tâches ; au-delà, passer `--input` avec une liste plus longue.
- Le lien tâche vers PR vient de `prState` de la tâche : une reprise sur une PR déjà ouverte compte comme tâche sans PR mergée.
- Test : `tests/harness/factory-cost-report-test.sh` (hors réseau).
