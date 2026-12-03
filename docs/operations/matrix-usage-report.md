# Matrix — rapport d'usage agrégé sur 30 jours (PLT-717)

Lot statique de PLT-269 (« 2 membres et 1 agent actifs pendant 30 jours »). Le
parent garde la validation runtime et la décision finale : ce lot prépare la
preuve, il ne la prend pas.

## Décision rendue

Sur 30 jours : au moins 2 comptes humains et au moins 1 compte de service ont
une activité Matrix. Statuts : `PASS` (code 0) critère atteint, `FAIL` (code 1)
critère non atteint, `NOT_PROVEN` (code 2) données insuffisantes, `BLOCKED`
(code 2) contrat ou usage invalide.

```bash
bash scripts/matrix-usage-report.sh --input /chemin/instantane.json
```

Le script ne lit que ce fichier : pas de réseau, pas de cluster, pas de secret.
Le rapport rend des compteurs agrégés : aucun identifiant de compte, aucun
identifiant nominatif, aucun contenu de message.

## Contrat d'entrée (v1)

```json
{"schema":"kube-ops/matrix-usage-snapshot/v1","source":"synapse-postgres",
 "generated_at":"2026-12-03T00:00:00Z","window":{"start":"2026-11-03T00:00:00Z","end":"2026-12-03T00:00:00Z"},
 "complete":true,"classification":{"source":"git-allowlist","complete":true},
 "accounts":[{"id":"@compte:smadja.dev","kind":"human","last_seen":"2026-12-01T09:00:00Z"}]}
```

`schema` (version), `source` (source autorisée), `window` (période couverte par
la source), `complete` (lecture non tronquée), `classification` (source du
classement humain/agent, caractère complet), `accounts` (`id` obligatoire,
`kind` `human`/`agent`, `last_seen` horodatage strict `YYYY-MM-DDTHH:MM:SSZ` ou
`null`). Le fichier porte des identifiants de compte : donnée personnelle, jamais
committée, jamais partagée.

## Source autorisée

Retenue : **la base PostgreSQL de Synapse** (`matrix-synapse-postgresql-fast`,
base `synapse`, déclarée en Git), en lecture seule ; le schéma de Job `psql` en
lecture existe déjà dans le dépôt (`scripts/pg-shared-app-restore-proof.sh`).
Tables utiles : `users` (inventaire, `user_type`), `sessions` et `user_ips`
(`last_seen`). Aucun contenu de message n'est lu.

```sql
SELECT u.name AS account, u.user_type AS user_type,
       GREATEST(MAX(s.last_seen), MAX(i.last_seen)) AS last_seen
FROM users u
LEFT JOIN sessions s ON s.user_id = u.name
LEFT JOIN user_ips i ON i.user_id = u.name
WHERE u.deactivated IS NOT TRUE
GROUP BY u.name, u.user_type;
```

La requête, l'unité de `last_seen` et sa conversion ISO sont à valider au
runtime par le parent : l'instantané porte de l'ISO, la requête peut produire un
epoch.

Écartées : **Prometheus / Grafana Cloud** et **Loki** (lecture autorisée par
`scripts/kubectl-ro.sh get --raw`, mais Matrix n'a aucune configuration de
scrape en Git et Synapse n'expose pas d'activité par compte : un « compte actif »
déduit de compteurs de requêtes serait une métrique inventée) et l'API
d'administration Synapse (inventaire et `user_type`, pas l'activité ; son jeton
est un secret, hors de ce lot).

## Distinction humain/agent

`users.user_type` ne distingue pas un compte de service créé par l'API client
(il reste `regular`). La classification fiable vient d'une liste déclarée en
Git : les comptes humains déclarés dans Authentik
(`k8s/infrastructure/auth/authentik/extra/blueprints/groups.yaml`, dont le
`preferred_username` devient le localpart Matrix) et les comptes de service
Matrix. Tant que cette liste n'est pas déclarée, le champ `kind` ne peut pas
être produit : le rapport affiche `CHECK matrix-usage-split FAIL` et ne tranche
pas (`NOT_PROVEN`) — comportement voulu, pas une panne.

## Limites

1. `last_seen` est la dernière activité connue : le rapport prouve qu'un compte
   a été actif dans la fenêtre, pas à quelle fréquence.
2. Un compte sans `last_seen` n'est pas compté comme actif (`no_date`) : pas de
   preuve, pas de compte.
3. Le rapport ne dit rien de la qualité de service de Matrix : c'est un
   critère d'usage, et `NOT_PROVEN` est une preuve manquante, pas un échec.

## Suite (lot parent PLT-269)

1. Collecter l'instantané (Job `psql` en lecture ou API d'administration) dans
   un fichier local hors dépôt, lancer le script chaque semaine et comparer les
   rapports d'une semaine à l'autre.
2. Trancher : `PASS` → Matrix reste justifié ; `FAIL` → la décision de retrait
   appartient au parent (hors périmètre de ce lot). Aucun CronJob n'est créé
   par ce lot : la cadence hebdomadaire reste à décider par le parent.
