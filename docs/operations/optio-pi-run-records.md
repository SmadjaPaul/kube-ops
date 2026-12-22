# Optio : collecte des enregistrements de run Pi (PLT-980)

Le runner Pi imprime une ligne `FACTORY_PI_RECORD=<json>` à la fin de chaque run, au format
`factory-event.v1` (contrat : agent-harness, `docs/factory-run-records.md`). Optio la garde dans le journal
de la tâche. `scripts/optio/pi-run-records.sh` relit ces journaux et rend un NDJSON, sans modèle et en
lecture seule.

```bash
bash scripts/optio/pi-run-records.sh > run-record.jsonl              # sept jours
bash scripts/optio/pi-run-records.sh --hours 24 > run-record.jsonl
```

Variables : `OPTIO_API_TOKEN`, `OPTIO_API_URL`, `OPTIO_WORKSPACE_ID`, comme
[optio-factory-report.md](optio-factory-report.md). Le fichier se lit ensuite dans agent-harness avec
`run_records.py --file` ou `verify_adoption.py --records`. Il nomme des tickets et des dépôts privés : ne
pas le déposer dans ce dépôt, qui est public.

## Contrôles

- Le journal contient aussi la sortie de l'agent. Seuls les champs du contrat sortent, validés un à un, et
  `task_id` doit être la tâche lue. Une ligne refusée est comptée (`rejected`), jamais affichée.
- `repo` et `ticket` viennent de la tâche Optio. `branch` ne sort que si elle vaut `optio/task-<id>`.
- Un préfixe de jeton connu dans un champ, ou un coût de plus de 100 USD, fait refuser la ligne.
- `failure_cause` suit la liste fermée d'agent-harness (`failure-cause.mjs`) ; un code inconnu devient
  `runner_exception`. Ajouter ici tout nouveau code.
- Un agent peut encore imprimer une ligne valide pour sa propre tâche : ces chiffres servent à la mesure,
  jamais à une décision de merge ou d'admission.
- Le dernier run `completed` d'une tâche devient `pr_merged` ou `pr_refused` quand Optio donne sa PR mergée ou
  fermée : une PR compte une fois par `task_id`, même avec plusieurs runs (`prs` dans le compte rendu).
- Un run rejoué porte le même `event_id` : la ligne la plus récente est gardée.
- `bundle_ref` ne sort que sous la forme `dépôt@sha256:<64 caractères hexadécimaux>`.
- `--api-url` et `OPTIO_API_URL` n'acceptent que le service Optio du cluster ou `http://127.0.0.1:<port>`
  (`localhost` aussi) : le jeton ne part vers aucun autre hôte.
  Les variables de proxy et `~/.curlrc` sont ignorés.

## Limites

- Codes de retour : 0 succès, 1 erreur de lecture, 2 usage, 3 collecte partielle. Le code 3 signale un
  journal illisible, un journal à 100 lignes ou une liste de 200 tâches qui ne couvre pas la période.
  Les événements lus sortent quand même ; réduire `--hours` et lancer plus souvent.
- Zéro enregistrement est normal tant que l'image Pi promue n'émet pas la ligne.
- Rien n'est planifié ni stocké par ce dépôt : le travail Optio et la destination restent à choisir.

Test, hors réseau : `bash tests/harness/optio-pi-run-records-test.sh`.
