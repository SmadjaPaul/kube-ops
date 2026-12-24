# Coût par livraison de la factory (PLT-637, PLT-603)

`scripts/factory-cost-report.sh` rend, avec les mêmes règles chaque jour ou chaque semaine, un rapport
comparable du coût de la factory. Il relit la liste des tâches de l'API Optio (`GET /api/tasks?limit=200`,
comme `scripts/optio/factory-report.sh`) : lecture seule, sans modèle, sans nouveau service.

```bash
bash scripts/factory-cost-report.sh --hours 168             # semaine (défaut)
bash scripts/factory-cost-report.sh --hours 24 --requests   # jour, avec les requêtes lues dans les journaux
bash scripts/factory-cost-report.sh --input tasks.json      # relecture locale
```

Variables : `OPTIO_REPORT_TOKEN` (jeton dédié au reporting, prioritaire) ou `OPTIO_API_TOKEN`, `OPTIO_API_URL` (service Optio du cluster ou port-forward local, sinon code 2),
`OPTIO_WORKSPACE_ID`. `--dump FILE` garde la liste lue : une seule collecte sert les deux rapports (voir
« Planification »).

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

## Planification (PLT-637, PLT-642)

Travail Optio « Coût par livraison de la factory (factory-cost-report.sh) » : une collecte, deux rapports.
Même patron que le triage ([optio-triage.md](optio-triage.md), « Configuration du travail ») : commande
téléchargée depuis `main`, lue seule, sans modèle.

| Élément | Valeur |
|---|---|
| Type | travail de commande (`shell`), propriétaire « moi », `controllerAccess` off |
| Secrets de pod | `OPTIO_REPORT_TOKEN`, `LINEAR_INTAKE_KEY` ; ni le dispatch ni le triage ne reçoivent `OPTIO_REPORT_TOKEN` |
| Planification | `0 7 * * 1` (lundi 07:00, Europe/Paris) |
| Instances | 1 pod, 1 exécution à la fois, aucune reprise |

Commande :

```bash
set -eu; d=$(mktemp -d); b=https://raw.githubusercontent.com/smadjapaul/kube-ops/main/scripts
curl -fsSL -m 30 "$b/factory-cost-report.sh" -o "$d/c.sh"; curl -fsSL -m 30 "$b/optio/factory-report.sh" -o "$d/w.sh"
export OPTIO_WORKSPACE_ID=c96f5285-7175-4f7b-87c5-18a9ddbce898
bash "$d/c.sh" --hours 168 --requests --dump "$d/tasks.json" > "$d/cost.md"
bash "$d/w.sh" --weekly --input "$d/tasks.json" > "$d/weekly.md"
(umask 077; printf 'Authorization: %s\nContent-Type: application/json\n' "$LINEAR_INTAKE_KEY" > "$d/h")
post() { jq -n --rawfile b "$2" --arg i "$1" --arg t "$3" '{query:"mutation($i:String!,$b:String!){commentCreate(input:{issueId:$i,body:$b}){success}}",variables:{i:$i,b:($t+"\n\n"+$b)}}' > "$d/q.json"; curl -fsS -m 30 -H @"$d/h" --data @"$d/q.json" https://api.linear.app/graphql | jq -e '.data.commentCreate.success == true'; }
post 7bd4d0e3-2853-4613-9f86-d3bc8da231a1 "$d/cost.md" "optio-cost-report (hebdomadaire, automatique)"
post 66c269c0-dc70-4e4c-8c5d-76952da1f6c2 "$d/weekly.md" "optio-weekly (bilan hebdomadaire, automatique)"
```

Le résultat est un commentaire Linear : coût par livraison sur PLT-637, bilan des blocages sur PLT-642.

### Jeton dédié (à faire par Paul, aucune valeur dans le dépôt)

Le jeton de l'API Optio n'est dans aucun pod d'agent généraliste. Le travail ci-dessus peut tourner avec
`OPTIO_API_TOKEN` (secret privé déjà présent, partagé avec le dispatch et le triage) ; pour le limiter au
reporting, créer un secret privé distinct :
1. Dans Optio (Settings, API tokens), créer un jeton nommé `reporting` (lecture : `GET /api/tasks`).
2. Dans Optio (Settings, Secrets, portée « user »), enregistrer sa valeur sous le nom `OPTIO_REPORT_TOKEN`.
3. Dans le travail, remplacer `OPTIO_API_TOKEN` par `OPTIO_REPORT_TOKEN` dans les secrets de pod. Le script lit
   `OPTIO_REPORT_TOKEN` en premier : aucun changement de commande.
4. Si Optio ne sait pas borner un jeton à la lecture, le jeton reste celui du dispatch ; le dire dans le ticket.

### Observation sans session

Une fois le premier rapport publié (fait le 01/12 : `true` en sortie du premier passage), la planification
tourne seule. Les fenêtres d'observation de PLT-637 (une semaine de rapports) et de PLT-642 (deux bilans de
suite) courent sans aucune session Claude : lire les commentaires `optio-cost-report` et `optio-weekly`
dans les tickets à la fin de la fenêtre. Arrêter : désactiver le travail dans Optio.

## Limites

- La liste est bornée à 200 tâches ; au-delà, passer `--input` avec une liste plus longue.
- Le lien tâche vers PR vient de `prState` de la tâche : une reprise sur une PR déjà ouverte compte comme tâche sans PR mergée.
- Test : `tests/harness/factory-cost-report-test.sh` (hors réseau).
