# Optio : limites de capacité (PLT-519)

Ce document fait foi pour le nombre d'agents Optio simultanés sur `homelab` (namespace `optio`, chart
`oci://ghcr.io/jonwiggins/optio` 0.26.12). Exploitation : `docs/operations/optio.md`, tickets : `docs/operations/optio-intake.md`.

## Trois plafonds

| Plafond | Valeur | Où le changer |
|---|---|---|
| Agents simultanés | `OPTIO_MAX_CONCURRENT=10` | `k8s/applications/platform/optio/kustomization.yaml` (patch du Deployment `optio-api`, conteneur `api`) |
| Reprises automatiques par tâche | `OPTIO_MAX_AUTO_RESUMES=3` | idem, même patch |
| Tâches en file, agents par pod du dépôt `kube-ops` | 10 tâches, 5 agents par pod, 2 pods | réglages du dépôt dans l'interface Optio : hors Git (travail privé) |

Le chart 0.26.4 n'expose aucune valeur pour ces deux variables (amont : 5 agents, 10 reprises) : le patch les pose.

## Quotas du namespace `optio` (`k8s/applications/platform/optio/quota.yaml`)

| Objet | Valeur | Portée |
|---|---|---|
| ResourceQuota `optio-agents` | PVC 24, stockage 240 Gi, requêtes CPU 8 et mémoire 24 Gi, limites CPU 40 et mémoire 80 Gi | namespace entier : API, Redis, agents |
| ResourceQuota `optio-agent-pods` | 12 pods | pods **sans** PriorityClass : API (1 pod) + Redis (1 pod) ⇒ **10 pods d'agents** au plus |
| LimitRange `optio-container-defaults` | requêtes 250m / 512Mi, limites 2 CPU / 4Gi par conteneur, PVC 20 Gi au plus | conteneurs et volumes sans valeur explicite |

Le CronJob de maintenance `optio-secret-sync` porte la PriorityClass `optio-maintenance`
(`k8s/infrastructure/security/optio-agents/priorityclass.yaml`) : il ne compte pas dans les 12 pods.
Chaque pod d'agent porte 2 PVC (home, workspace) de 10 Gi : 24 PVC et 240 Gi ⇒ 12 pods de dépôt au plus,
moins les PVC orphelins conservés (PLT-661), qui occupent aussi le quota.

## Dépôts admis sur Pi

Les dépôts de `pi.admit` (`scripts/optio/pi-release.json`) n'ont pas de quota propre : leurs pods de dépôt
sont comptés par le quota `optio-agent-pods` (10 agents au plus) comme ceux des autres dépôts. Admettre
`website` (profil `web`, merge humain inchangé) ouvre un dépôt de plus à la file, pas une capacité de plus.
Le coupe-circuit Pi (PLT-691) peut suspendre une admission après des échecs qualifiés, sans modifier aucun
fichier Git.

## Ce que consomme un agent

`k8s/applications/platform/optio/values.yaml` ne fixe pas de ressources pour les agents : un conteneur qui
n'en déclare pas retombe sur le LimitRange (250m / 512Mi de requête, 2 CPU / 4Gi de limite). Les réglages
du dépôt `kube-ops` (mémoire 2 à 8 Gi, CPU 0.5 à 4) sont plus larges : 10 agents à 8 Gi = 80 Gi, tout le
quota mémoire du namespace → le pod est refusé. À un agent par pod : 0.75 CPU et 2.3 Gi de requête.

## Ce que consomme le setup du pod

`.optio/setup.sh` écrit les outils de contrôle dans `$HOME/.local/bin` et le python épinglé dans
`$HOME/.local/python`, donc dans le PVC home de 10 Gi du pod : environ 600 Mio au total, dont 55 Mio pour
`helm` et 58 Mio pour `kubectl` (PLT-655). Le budget de démarrage est de 240 s ; passé ce délai, les outils
restants sont signalés ABSENT et le pod démarre quand même. Cette empreinte reste marginale devant les 10 Gi
du PVC home : elle ne change pas le nombre de pods d'agents que le quota autorise.

## Ce que consomme la porte locale

`just check` est borné par le pod qui l'exécute (PLT-869) : la concurrence suit le quota CPU du
cgroup et la place mémoire libre du pod (512 Mio par contrôle en parallèle), chaque contrôle a un
temps maximum (1800 s) et la porte un budget global (3600 s) ; les journaux des contrôles sont
supprimés à la fin. Un pod peut donc lancer la porte entière sans dépasser sa limite mémoire
(2 à 8 Gi, partagée avec les autres agents du pod) ni le temps de la tâche ; les contrôles non
démarrés, arrêtés ou tués sont comptés dans le résumé, pas perdus.

Deux contrôles de la liste locale exigent un outil que le pod n'a pas (`rsync` pour
`tests/harness/scaffold-app-secrets-test.sh`, `sqlite3` pour `tests/harness/aiostreams-sqlite-restore-test.sh`) :
ils échouent sur cette absence nommée, hors de la liste CI. Les outils du pod restent ceux de
`mise.toml`.

## Lever une limite

1. `k8s/applications/platform/optio/quota.yaml` **avant** `OPTIO_MAX_CONCURRENT` : sinon l'API server
   refuse le pod (`Forbidden: exceeded quota`) et Optio cesse de prendre du travail en silence.
2. `OPTIO_MAX_CONCURRENT` et `OPTIO_MAX_AUTO_RESUMES` dans `k8s/applications/platform/optio/kustomization.yaml`.
3. Les réglages par dépôt (tâches en file, agents par pod) sont dans l'interface Optio : hors de la boucle Git → Argo.
4. `just check` → PR → merge → Argo réconcilie ; retour arrière : revert du commit.

Les volumes d'agents sont conservés avec leur StatefulSet (PLT-661,
`k8s/infrastructure/security/optio-agents/volume-retention.yaml`) : le travail non poussé d'une tâche
`needs_attention` survit à la suppression du StatefulSet. Les PVC orphelins occupent quand même une
place du quota de 24 : leur nettoyage est décrit dans [optio-entretien.md](optio-entretien.md).

## Surveillance et preuve

`k8s/infrastructure/monitoring/prometheus-stack/optio-rules.yaml` : `OptioAgentVolumesNearlyFull` (75 % des PVC),
`OptioAgentSlotsStuck` (plus de place depuis 3 h). Preuve STATIC : valeurs lues dans Git, cluster non vérifié.

Le bilan hebdomadaire (`bash scripts/optio/factory-report.sh --weekly`, voir
`docs/operations/optio-factory-report.md`) classe les blocages de la factory par cause : un quota atteint
y apparaît en cause `quota`, un budget de requêtes épuisé en cause `budget de requêtes`, avec le nombre de
tâches et de tickets touchés. Une cause récurrente donne un seul ticket à ouvrir, que la fiche de capacité
suit d'une semaine à l'autre.

## Audit statique des tickets candidats (PLT-722)

`scripts/optio/ticket-quality-audit.py` relit un export de tickets et signale les défauts de préparation
(dépôt absent, ambigu ou non admis ; preuve de fin non définie ; dépendance sans état connu, y compris
archivée ; verrou incohérent ; périmètre réparti en sous-tickets). Les constats sont des recommandations :
ni label, ni clôture, ni appel de modèle. Preuve STATIC : sortie JSON déterministe du script sur une
fixture synthétique (`tests/harness/optio-ticket-quality-audit-test.sh`) ; le contrat d'entrée réutilisable
est décrit dans l'en-tête du script.

Un lot dont la forme ne permet pas de lire les tickets est refusé (code 2) : un rapport sans constat ne
vaut pas « lot relu ». Le constat « dépendance archivée » n'atteint que les exports qui portent le champ
d'archivage du bloqueur (`archivedAt` ou `archived`) : c'est l'appelant qui l'ajoute à l'export.
