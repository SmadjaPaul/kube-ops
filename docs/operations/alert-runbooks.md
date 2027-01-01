# Runbooks des alertes locales (Prometheus)

Chaque alerte d'une règle locale porte un `runbook_url` : ici, sur son ancre, quand le runbook est dans ce document ; dans un autre document d'exploitation quand il est ailleurs (NVMe, UPS, Django, homelab-infra). Format par alerte : **Signal** (ce que l'alerte mesure), **Première vérification** (commande en lecture seule via `scripts/kubectl-ro.sh`), **Action** (ce qui corrige la cause). Une alerte sans action possible doit être retirée ou passée en `info`.

Routage : `critical` va sur ntfy (téléphone), sauf trois alertes Velero envoyées à `null` et couvertes par Grafana Cloud (PLT-759, voir leur section). `warning` et `info` vont sur le receiver Alertmanager `null`, sauf les `warning` `Optio.*`, `LonghornBackupOrphans` et `FinopsPlatformCostHigh`, envoyées aussi sur ntfy. Le receiver `null` ne rend pas un `warning` muet : la règle Grafana Cloud `local_warnings_digest` (homelab-infra `terraform/grafana-cloud`) relit toutes les `ALERTS` locales `severity="warning"` actives et les envoie au digest du téléphone, groupé toutes les 12 h. N'ajoute donc pas de route Alertmanager pour un `warning` : ce serait un doublon, justifié seulement si 12 h est trop long. `info` n'est pas notifiée : elle est visible dans Prometheus et Alertmanager. `InfoInhibitor` ne notifie jamais : sa règle du chart est désactivée (PLT-664), elle n'a aucune action ; l'inhibition réelle est celle d'Alertmanager (`inhibit_rules`), inchangée.

Niveau d'automatisation (PLT-992, D-2026-12-21-02 de homelab-infra) : chaque alerte porte un label `automation`, contrôlé par `tests/harness/prometheus-rule-contract-test.sh`.

| Niveau | Qui agit |
|---|---|
| `reflex` | une action fixe et réversible, sans LLM (ex. garde quota du dispatch pour `MiniMaxQuotaWindowExhausted`) |
| `investigate` | une investigation Grafana Assistant en lecture seule, puis un ticket ; niveau par défaut des règles du chart |
| `runbook:<nom>` | un correctif connu, par PR ou par une skill existante ; aucune alerte aujourd'hui (rotation des jetons : PLT-994) |
| `human` | Paul : geste physique, jeton à recréer, achat, suppression ou décision. Une sauvegarde en échec n'est jamais relancée automatiquement |

Le label décrit le niveau voulu ; il ne déclenche rien par lui-même. Vers Grafana : Alloy exporte déjà `ALERTS{alertstate="firing"}` avec tous les labels. Une seule règle Grafana Cloud relira les alertes `severity="critical"` et `automation="investigate"` (homelab-infra `terraform/grafana-cloud`, PLT-975). Aucun récepteur Alertmanager n'est ajouté.

PLT-664 (top 5 du bruit d'alertes, 30/11/2026) : `ArgoCDOrphanedResourcesPresent` et `InfoInhibitor` sont retirées (état permanent sans action possible). `KubeJobFailed`, `KubeJobNotCompleted` et `KubePdbNotEnoughHealthyPods` sont portées par `k8s/infrastructure/monitoring/prometheus-stack/batch-pdb-rules.yaml` : même métrique, fenêtre utile au lieu d'un état permanent.

### FinopsPlatformCostHigh
- **Signal** : le coût connu du mois de Cloudflare, GCP, GitHub et Oracle dépasse 15 € (abonnements de modèles exclus). Envoyée par le CronJob `monitoring/finops` à l'API d'Alertmanager, pas par une règle Prometheus ; rappel ntfy toutes les 120 h. « Partiel » : une part est inconnue, le vrai total peut être plus haut.
- **Première vérification** : tableau Grafana « Coûts », puis `bash scripts/kubectl-ro.sh logs -n monitoring job/<dernier job finops> | grep -E '^finops_(platform|source_status|cost)'`.
- **Action** : réduire l'usage de la plateforme en cause, ou changer son budget et le seuil dans `k8s/infrastructure/monitoring/finops/montants.json`.

### LonghornBackupOrphans
- **Signal** : R2 garde des sauvegardes de volumes Longhorn supprimés depuis 24 h ; la rétention Longhorn ne les purge plus. Rappel ntfy toutes les 120 h.
- **Première vérification** : lister les volumes sauvegardés qui n'existent plus. Un `BackupVolume` se nomme `<volume>-<hash>` : comparer `.spec.volumeName`, jamais son nom, à `volumes.longhorn.io`.

  ```bash
  d=$(mktemp -d) &&
  bash scripts/kubectl-ro.sh get backupvolumes.longhorn.io -n longhorn-system -o jsonpath='{range .items[*]}{.spec.volumeName}{"\n"}{end}' >"$d/sauvegardes" &&
  bash scripts/kubectl-ro.sh get volumes.longhorn.io -n longhorn-system -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' >"$d/volumes" &&
  test -s "$d/volumes" &&
  comm -23 <(sort -u "$d/sauvegardes") <(sort -u "$d/volumes")
  ```

  Une ligne vide ou une commande en échec ne prouve aucun orphelin.
- **Action** : aucune suppression sans mandat du propriétaire (Paul) : elle est irréversible. Avec son mandat, passer par les objets `BackupVolume` de Longhorn (le nom de chacun se lit avec `-o custom-columns=NAME:.metadata.name,VOLUME:.spec.volumeName`), jamais par les objets R2.

### ArgoCDApplicationDegraded
- **Signal** : une Application Argo CD est `Degraded` depuis 5 min.
- **Première vérification** : `bash scripts/kubectl-ro.sh get applications -n argocd` puis `describe` de l'Application concernée.
- **Action** : corriger le manifeste dans Git (jamais de correction directe dans le cluster). Si la ressource est volontairement absente, documenter l'exception.

### ArgoCDApplicationOutOfSync
- **Signal** : désynchronisation entre Git et le cluster depuis 15 min.
- **Première vérification** : `get application <app> -n argocd -o jsonpath='{.status.sync}'` et le diff.
- **Action** : si Git est la référence, laisser Argo réconcilier ou merger le correctif. Si le runtime est la bonne version, la reporter dans Git.

### ArgoCDApplicationSyncFailed
- **Signal** : le dernier sync a échoué.
- **Première vérification** : `get application <app> -n argocd -o yaml` (champ `status.operationState.message`).
- **Action** : corriger l'erreur de manifeste ou de hook. Pour un sync bloqué, voir `scripts/argo-terminate-stuck-sync.sh`.

### ArgoCDOrphanedResourcesGrowing
- **Signal** : le nombre d'orphelins dépasse son maximum des 7 derniers jours (PLT-995). Les Jobs, pods et volumes créés à l'exécution font osciller le compte : une hausse qui reste sous ce maximum n'est pas signalée. L'alerte reste active 6 h.
- **Première vérification** : la liste des orphelins dans l'UI Argo ou `status.resources` de l'Application (`scripts/argo-orphan-inventory.sh`).
- **Action** : traiter la cause de la croissance (souvent un chart qui change de nom de ressource) avant de nettoyer. Voir `docs/operations/argo-orphan-cleanup.md`.

### KubeJobFailed
- **Signal** : un Job est en échec depuis moins de 6 h. La fenêtre est bornée (PLT-664) : un échec d'hier n'est plus signalé, le Job reste dans l'historique.
- **Première vérification** : `bash scripts/kubectl-ro.sh get jobs -A` puis `logs` du Job concerné.
- **Action** : corriger la cause dans le dépôt (image, commande, droits, base). Chaque CronJob ne garde qu'un échec (`failedJobsHistoryLimit: 1`) et son Job finit supprimé après 24 h (`ttlSecondsAfterFinished`), sauf les CronJob qui conservent leurs journaux (drill Velero, fumées Home Assistant).

### KubeJobNotCompleted
- **Signal** : un Job est actif depuis plus de 12 h, et moins de 24 h. Au-delà, c'est un objet à nettoyer, pas une alerte à garder allumée (PLT-664). Les Jobs `optio/optio-wf-*` sont écartés : leur conteneur est permanent.
- **Première vérification** : `bash scripts/kubectl-ro.sh get jobs -A` puis `describe` du Job (`activeDeadlineSeconds`, conditions) et `logs` de son pod.
- **Action** : tous les CronJob du dépôt ont une `activeDeadlineSeconds` : un Job bloqué doit être tué par le contrôleur. Si le Job n'appartient à aucun CronJob du dépôt (créé par une application), le supprimer après lecture de ses journaux.

### KubePdbNotEnoughHealthyPods
- **Signal** : une PodDisruptionBudget a moins de pods healthy que son minimum, sur un workload de plus d'un pod. Une PDB d'un seul pod est exclue (PLT-664) : elle ne peut pas être violée, l'alerte n'y a pas d'action.
- **Première vérification** : `bash scripts/kubectl-ro.sh get pdb -A` puis `get pods -n <namespace>` et `describe` du pod qui n'est pas ready.
- **Action** : corriger le workload (readiness probe, ressources, dépendance). La disponibilité d'un workload à un seul pod est portée par les alertes de déploiement et de pod.

### AIOStreamsRouteProbeFailed
- **Signal** : la sonde blackbox de la route AIOStreams échoue depuis 10 min.
- **Première vérification** : `get pods -n media` pour AIOStreams, puis `get httproute` et les logs du pod.
- **Action** : redémarrer ou corriger la route si le pod est sain. Si le service est retiré, retirer la sonde.

### V1UserReadySyntheticProbeFailed
- **Signal** : la sonde synthétique du parcours utilisateur V1 échoue depuis 10 min.
- **Première vérification** : l'état de la route publique et du service cible (`get httproute`, `get endpointslice`).
- **Action** : rétablir le service cible. Ne pas désactiver la sonde pour faire passer l'alerte.

### V1UserReadyProbeSuccessRatioLow
- **Signal** : sur 1 h, moins de 90 % des relevés d'une sonde V1 réussissent, pendant 30 min. Les échecs peuvent être isolés.
- **Première vérification** : la courbe `probe_success{target="..."}`, puis la route publique et le service cible (`get httproute`, `get endpointslice`).
- **Action** : corriger la cause des échecs. Ne pas désactiver la sonde. `home-assistant-ui` est exclue jusqu'au 31/12/2026 (PLT-389).

### PostmillReadinessProbeFailed
- **Signal** : `http://postmill.postmill.svc/api/health/ready` échoue depuis 10 min (backend, base ou Valkey injoignable, ou flux réseau coupé).
- **Première vérification** : `get pods,endpointslice -n postmill`, puis `logs -n postmill deploy/postmill -c postmill --tail=100`.
- **Action** : rétablir la dépendance en cause ; après une montée de version, voir [postmill-upgrade.md](../runbooks/postmill-upgrade.md). Ne pas désactiver la sonde.

### AtelierVideoReadinessProbeFailed
- **Signal** : `http://atelier-video.atelier-video.svc:8000/sante` échoue depuis 10 min (pod absent, données non inscriptibles, modèle absent ou flux réseau coupé).
- **Première vérification** : `get pods,endpointslice -n atelier-video`, puis `logs -n atelier-video deploy/atelier-video -c atelier --tail=100`.
- **Action** : rétablir le volume, le modèle (Job `atelier-video-modele-*`) ou le flux en cause. Ne pas désactiver la sonde.

### AtelierVideoRestarted
- **Signal** : dans l'heure, le conteneur `atelier` a été tué faute de mémoire (OOMKilled) ou a redémarré au moins 2 fois.
- **Première vérification** : `describe pod -n atelier-video` (dernière raison de fin), puis `logs -n atelier-video deploy/atelier-video -c atelier --previous`.
- **Action** : relancer le rendu perdu. Si la mémoire manque, relever la limite du conteneur dans `deployment.yaml` ou réduire le travail demandé.

### DnsExactResolverDown
- **Signal** : le résolveur dns-exact-resolver n'est plus scrapé ou est indisponible depuis 5 min.
- **Première vérification** : `get pods -n dns-exact-resolver` et `events`.
- **Action** : corriger le pod (image, configuration) ; vérifier le ServiceMonitor si seules les métriques manquent.

### DnsExactResolverServfail
- **Signal** : plus de 5 % de réponses SERVFAIL pendant 10 min.
- **Première vérification** : logs du résolveur et résolution d'un nom de test.
- **Action** : vérifier l'amont DNS et la configuration des zones.

### DnsExactResolverHighLatency
- **Signal** : latence p95 au-dessus de 500 ms pendant 10 min.
- **Première vérification** : charge du pod (`top`) et état de l'amont.
- **Action** : augmenter les ressources si la charge est réelle ; sinon investiguer l'amont.

### EtcdWalFsyncSlow
- **Signal** : latence p99 de fsync du WAL etcd élevée pendant 10 min.
- **Première vérification** : `get --raw` sur `etcd_disk_wal_fsync_duration_seconds` et iowait de l'hôte.
- **Action** : traiter le disque du nœud de contrôle (PLT-417, PLT-463). Pas de réglage logiciel seul.

### EtcdDatabaseFragmented
- **Signal** : plus de 50 % de la base etcd est de l'espace libre.
- **Première vérification** : taille de la base par membre.
- **Action** : défragmenter pendant une fenêtre calme. Pas d'urgence : `warning`, pas de notification immédiate (digest Grafana Cloud).
- La règle du chart `etcdDatabaseHighFragmentationRatio` est désactivée (même fait). Le quota reste couvert par `etcdDatabaseQuotaLowSpace` et `etcdExcessiveDatabaseGrowth`.

### ControlPlaneComponentRestarting
- **Signal** : un composant du plan de contrôle redémarre plus d'une fois par heure.
- **Première vérification** : `events` du namespace `kube-system` et `logs --previous` du pod.
- **Action** : traiter la cause (souvent PLT-417). Ne pas augmenter le délai de l'alerte.

### FactoryTempoDown
- **Signal** : le backend de traces Tempo est indisponible depuis 10 min.
- **Première vérification** : `get pods -n monitoring` pour Tempo, puis ses logs.
- **Action** : redémarrer ou restaurer Tempo ; les traces perdues ne se rattrapent pas.

### ExternalSecretSyncFailingLong
- **Signal** : un ExternalSecret n'est pas synchronisé depuis plus d'1 h. Le Secret monté ne se met plus à jour.
- **Première vérification** : `describe externalsecret <name> -n <ns>` (champ `Message`). `SecretSyncedError` avec « could not get secret data » = clé absente dans Doppler `cluster/prd`.
- **Action** : rétablir la clé dans Doppler (`scripts/doppler-safe.sh has <KEY>`), puis forcer une resynchronisation. Ne jamais écrire la valeur dans Git ni dans le chat.

### VeleroScheduleNoSuccess
- **Signal** : un Schedule Velero a été tenté mais n'a jamais réussi depuis 6 h.
- **Première vérification** : `get backups -n velero` filtré sur le schedule, et les logs du pod Velero.
- **Notification** : aucune depuis PLT-759 (routage `null` dans Alertmanager). Le téléphone reçoit la règle Grafana Cloud `backup_failed_or_stale` (branches `velero-stale`, `velero-never-succeeded`, `velero-failed`), qui couvre aussi un ordonnanceur muet. Délais : réussite de plus de 48 h, puis 60 min ; Schedule sans aucun succès, 60 min après un essai raté (ou 48 h après sa création s'il n'est jamais tenté) ; arrêt du homelab : 30 min de garde au retour. La règle reste pour le diagnostic.
- **Action** : corriger la cause de l'échec (stockage R2, identifiants, PVC). Vérifier que le Schedule existe toujours dans Git.
- **Node plein** : `OutOfpods` dans les logs de Velero veut dire que le kubelet a rejeté le pod de sauvegarde d'un volume : la sauvegarde finit `PartiallyFailed` et le volume n'est pas copié. Comme les compteurs repartent à zéro au redémarrage de Velero, un seul échec de ce genre suffit ensuite à déclencher l'alerte. Libérer des places (ou augmenter `maxPods`, dans homelab-infra), puis relancer la sauvegarde depuis le Schedule.

### ArcRunnerListenerDown
- **Signal** : le listener ou le contrôleur ARC est hors service depuis 15 min. Les jobs CI ne sont plus pris.
- **Première vérification** : `get pods -n arc-systems` et `events`.
- **Action** : redémarrer le contrôleur ou corriger sa configuration dans Git.

### CloudflareTunnelDown
- **Signal** : aucun pod cloudflared Ready depuis 5 min. Les routes externes sont coupées.
- **Première vérification** : `get pods -n cloudflared` (ou le namespace du tunnel), `logs`.
- **Action** : corriger le déploiement. Garder l'accès d'administration par le LAN avant toute modification.

### CloudflareTunnelNoConnection
- **Signal** : `cloudflared_tunnel_ha_connections` vaut 0 depuis 5 min : le pod tourne mais le tunnel n'a plus de lien avec le bord Cloudflare.
- **Première vérification** : `logs -n cloudflared ds/cloudflared`, état du tunnel dans Cloudflare.
- **Action** : corriger le jeton ou le réseau sortant. Garder l'accès d'administration par le LAN.

### HostDiskWriteLatencyHigh
- **Signal** : latence d'écriture disque élevée pendant 15 min sur un hôte.
- **Première vérification** : métriques `node_disk_*` du périphérique, iowait.
- **Action** : traiter le disque (PLT-417, PLT-463). Ne pas redémarrer un nœud sans vérifier etcd.

### HostIowaitHigh
- **Signal** : iowait supérieur au seuil pendant 30 min.
- **Première vérification** : `top` sur le nœud, processus en I/O.
- **Action** : identifier le consommateur d'I/O ; le plus souvent une sauvegarde ou un scrub.

### KyvernoAdmissionNoReadyReplica
- **Signal** : aucun pod Kyverno admission Ready depuis 5 min. Les déploiements peuvent être bloqués.
- **Première vérification** : `get pods -n kyverno`, `events`.
- **Action** : rétablir les pods (voir PLT-417 pour la cause etcd). Ne jamais passer les webhooks en ignore pour faire taire l'alerte.

### KyvernoAdmissionReplicasDegraded
- **Signal** : moins de 2 réplicas admission Ready pendant 15 min.
- **Première vérification** : identique à KyvernoAdmissionNoReadyReplica.
- **Action** : corriger les pods défaillants ; la cible est 3 réplicas (PLT-400).

### KyvernoAdmissionPodRestarting
- **Signal** : un pod Kyverno redémarre plus de 3 fois par heure.
- **Première vérification** : `logs --previous` du pod.
- **Action** : traiter la cause (lease perdue, etcd lent). Vérifier les webhooks en fail-open.

### FalcoCritical
- **Signal** : Falco a vu un événement de priorité critical ou plus dans un conteneur ou sur le nœud. La notification donne la règle, le namespace et le pod : un message par règle et par pod, puis au plus un par heure pour le même pod. Tous les événements et le détail (commande, utilisateur, connexion) restent dans Loki. Envoyée par falcosidekick, sans règle Prometheus (PLT-1030).
- **Première vérification** : lire l'événement complet dans Loki (`{namespace="falco"}` avec le nom de la règle), puis `describe pod` et `logs`. Chercher un déploiement, une session d'administration ou une tâche connue à la même heure. Un script qui teste un port avec `echo > /dev/tcp/hôte/port` déclenche aussi la règle « Redirect STDOUT/STDIN » : c'est un faux positif connu.
- **Action** : si l'événement est attendu, exclure ce cas précis dans `customRules` (`k8s/infrastructure/security/falco/falco-values.yaml`), jamais la règle entière. Pour « Redirect STDOUT/STDIN », ajouter un cas limité au conteneur, au processus, à son parent et à la destination : il passe en NOTICE sous « Known container stream on network socket » et reste dans Loki. S'il est inexpliqué, isoler l'application (NetworkPolicy ou zéro réplica par Git), garder les journaux, renouveler ses secrets.

### KyvernoWebhookCertExpiring
- **Signal** : le certificat TLS du webhook Kyverno (`kyverno-svc`) expire dans moins de 7 jours (sonde blackbox, PLT-470).
- **Première vérification** : `get pods -n kyverno` ; les contrôleurs Kyverno renouvellent ce certificat seuls : vérifier que le contrôleur d'admission tourne et que ses journaux ne montrent pas d'erreur de renouvellement.
- **Action** : rétablir le contrôleur ; ne jamais passer le webhook en ignore.

### KyvernoWebhookCertProbeFailed
- **Signal** : la sonde TLS de `kyverno-svc.kyverno.svc:443` échoue depuis 2 h.
- **Première vérification** : `get pods -n monitoring` (blackbox-exporter), NetworkPolicy egress de blackbox-exporter vers `kyverno:9443`, pods admission.
- **Action** : rétablir la sonde ; sans elle, l'expiration n'est plus surveillée.

### KyvernoWebhookFailOpen
- **Signal** : un webhook Kyverno est en fail-open : les politiques ne sont pas appliquées.
- **Première vérification** : `get validatingwebhookconfigurations` et l'état des pods admission.
- **Action** : rétablir les pods admission. Pendant la panne, aucune création de ressource n'est contrôlée : traiter en priorité.

### KyvernoWebhookFailOpenSustained
- **Signal** : des appels aux webhooks Kyverno passent en fail-open depuis au moins 10 min, en continu ou à répétition (écarts de moins de 15 min). Critical : notification téléphone. Une coupure brève (redémarrage d'un pod) reste dans le warning `KyvernoWebhookFailOpen`.
- **Première vérification** : `get pods -n kyverno` et `events -n kyverno`. Si `kube-scheduler`, `kube-controller-manager` et les contrôleurs CSI redémarrent aux mêmes heures, la cause est l'API ou etcd, pas Kyverno : lire `etcd_server_slow_apply_total`, `etcd_disk_wal_fsync_duration_seconds` et la charge du nœud.
- **Action** : réduire la charge du nœud, ou rétablir les pods admission si eux seuls sont en cause. Après le retour, contrôler les ressources créées pendant la coupure (rapports des politiques).

### KyvernoWebhookFailOpenRepeated
- **Signal** : au moins trois épisodes de fail-open des webhooks Kyverno sont terminés dans les 2 dernières heures, même brefs. Deux échecs séparés de moins de 5 min comptent pour un seul épisode. Critical : notification téléphone. L'alerte se ferme quand il reste moins de trois épisodes dans la fenêtre.
- **Première vérification** : vérifier d'abord si la mesure a été coupée (Prometheus redémarré ou cible API absente). Ensuite, la même que `KyvernoWebhookFailOpenSustained`. Comparer les heures des épisodes aux redémarrages de `kube-scheduler`, `kube-controller-manager` et Kyverno.
- **Action** : la même que `KyvernoWebhookFailOpenSustained`.

### KyvernoWebhookLatencyHigh
- **Signal** : p99 du webhook Kyverno au-dessus de 2 s pendant 15 min ; chaque création de pod est ralentie.
- **Première vérification** : charge des pods admission et politiques coûteuses.
- **Action** : réduire les règles coûteuses ou augmenter les ressources.

### KyvernoPolicyRejectionsRising
- **Signal** : plus de 10 refus en 30 min.
- **Première vérification** : `events` et le rapport des politiques.
- **Action** : corriger les manifestes fautifs dans Git. Ne pas assouplir une politique sans décision écrite.

### KyvernoBackgroundControllerDown
- **Signal** : aucun pod background ou reports Kyverno Ready depuis 15 min.
- **Première vérification** : `get pods -n kyverno`.
- **Action** : rétablir le contrôleur. Impact : rapports et nettoyage à l'arrêt, pas de blocage des créations.

### VeleroBackupFailure
- **Signal** : une sauvegarde planifiée Velero a échoué dans la dernière heure. Warning : pas de notification immédiate (digest Grafana Cloud).
- **Première vérification** : `get backups -n velero`, puis `describe backup <nom>`.
- **Action** : corriger la cause (R2, PVC, timeout). Relancer une sauvegarde manuelle après correction.

### VeleroBackupSkippedVolumes
- **Signal** : un backup planifié a sauté au moins un volume parce que le pod était `Pending` ou `Unknown`. La phase du backup reste `Completed`.
- **Première vérification** : Loki `{namespace="velero", container="velero"} |= "Skip pod volume" |= "<velero_schedule>"` (pod, namespace, phase), puis `get pods -n <ns>` et `get podvolumebackups -n velero -l velero.io/backup-name=<backup>`.
- **Action** : remettre le pod Running, puis lancer un backup depuis le Schedule ou attendre le passage suivant. Vérifier un `PodVolumeBackup` `Completed` par volume attendu. L'alerte s'éteint 25 h après le dernier volume sauté, ou au redémarrage d'Alloy : son extinction ne prouve pas un backup complet. Détail et limites : [velero-node-boot-catch-up.md](../runbooks/velero-node-boot-catch-up.md).

### VeleroBackupWithoutPodVolumes
- **Signal** : un backup réussi d'un Schedule qui attend des volumes (tous les Schedule de `velero` sauf `velero-daily-databases`, `velero-daily-invoice-ninja` (retiré, PLT-737) et `velero-daily-auth` (seuls volumes : des `emptyDir` exclus ; base dans CNPG, PLT-995), qui ne sauvegardent que des ressources Kubernetes) est `Completed` sans aucun `PodVolumeBackup` terminé. Les volumes attendus ne sont pas sauvegardés : le pod était absent au moment du backup, ou son volume n'a pas été demandé.
- **Première vérification** : `get backups -n velero` (dernier backup `Completed` du Schedule), puis `get podvolumebackups -n velero -l velero.io/backup-name=<backup>` (aucun objet) et `get pods -n <ns>` (pod absent, ou `Pending`/`Unknown`).
- **Action** : remettre le pod Running, puis relancer un backup du Schedule (`velero backup create --from-schedule <schedule>`) et vérifier qu'un `PodVolumeBackup` `Completed` est créé par volume attendu. Un backup `Completed` sans `PodVolumeBackup` n'est pas une sauvegarde des volumes.
- **Limites** :
  - Le compteur des `PodVolumeBackup` vient du node-agent : sans PodMonitor `node-agent`, aucune série n'est scrapée et l'alerte sonne sur chaque backup réussi. Vérifier le scrape avant de traiter l'alerte. Une cible `up` ne suffit pas : `scrape_samples_post_metric_relabeling{job="velero/node-agent"}` doit être supérieur à 0 après un backup (PLT-995).
  - Un `emptyDir` copié compte comme un `PodVolumeBackup` : si un PVC manque mais qu'un `emptyDir` du même Schedule est copié, l'alerte reste muette.
  - Une série PVB est neuve si elle a été vue dans les 2 h et jamais dans les 6 h d'avant. Il faut autant de backups avec une série neuve que de backups réussis en 2 h. Un redémarrage du node-agent, avant ou après le backup, ne fait donc plus sonner l'alerte (PLT-995).
  - L'alerte peut encore sonner à tort si le node-agent redémarre avant le premier scrape (30 s) d'un `PodVolumeBackup`, ou dans les 2 h qui suivent un backup manuel au nom arbitraire (hors convention `<schedule>-<horodatage>`) : vérifier `get podvolumebackups -n velero`.
  - Elle peut rester muette si Prometheus n'a rien collecté pendant les 6 h d'avant alors que le node-agent tournait, ou si un backup non réussi du même Schedule a produit un `PodVolumeBackup` dans les 2 h (ce backup a sa propre alerte, `VeleroBackupPartialFailure` ou `VeleroBackupFailure`).
  - Détail et limites : [velero-node-boot-catch-up.md](../runbooks/velero-node-boot-catch-up.md).

### VeleroBackupPartialFailure
- **Signal** : une sauvegarde planifiée Velero est partielle (dernière heure). Warning : pas de notification immédiate (digest Grafana Cloud).
- **Première vérification** : `describe backup <nom>` (erreurs et avertissements par ressource).
- **Action** : identifier la ressource en erreur et la corriger. Une sauvegarde partielle n'est pas une sauvegarde complète. Si le backup suit un démarrage du nœud : [velero-node-boot-catch-up](../runbooks/velero-node-boot-catch-up.md).

### VeleroBackupNotRunRecently
- **Signal** : un Schedule connu de Velero n'a aucune sauvegarde réussie depuis 48 h (y compris échecs de validation répétés ou ordonnanceur bloqué).
- **Première vérification** : `get schedules -n velero` (`PAUSED`, `LAST BACKUP`), les dernières sauvegardes, puis `get backupstoragelocations -n velero`.
- **Notification** : aucune depuis PLT-759 (routage `null` dans Alertmanager). Le téléphone reçoit la règle Grafana Cloud `backup_failed_or_stale` (branches `velero-stale`, `velero-never-succeeded`, `velero-failed`), qui couvre aussi un ordonnanceur muet. Délais : réussite de plus de 48 h, puis 60 min ; Schedule sans aucun succès, 60 min après un essai raté (ou 48 h après sa création s'il n'est jamais tenté) ; arrêt du homelab : 30 min de garde au retour. La règle reste pour le diagnostic.
- **Action** : rétablir le planning. Vérifier la restauration selon `docs/operations/velero-auth-databases-restore-drill.md`.
- **Limites** :
  - Un Schedule retiré sort de l'alerte tout de suite. Une suppression accidentelle est donc muette : comparer `get schedules -n velero` avec Git.
  - Un Schedule en pause reste en alerte après 48 h, et ne devient muet qu'au redémarrage de Velero. Un Schedule supprimé alors qu'il est en pause reste aussi en alerte jusqu'à ce redémarrage.
  - Velero absent (pod arrêté, 0 réplica) : les séries disparaissent et ces règles restent muettes. Elles ne couvrent pas ce cas. Signaux connus (Grafana Cloud) : sonde `Télémétrie absente : Velero` (`critical`, téléphone) ; sonde `Télémétrie absente : cible Velero` (`warning`, digest) ; `system_pod_crashloop` (`critical`) seulement si le pod boucle. Les sondes homelab `Télémétrie absente : CNPG` et `Télémétrie absente : restic` sont aussi `critical`. Définition : `telemetry_probes` dans [alert-rules.tf](https://github.com/SmadjaPaul/homelab-infra/blob/main/terraform/grafana-cloud/alert-rules.tf) (homelab-infra).
  - Sans aucun Backup `Completed` conservé après un redémarrage de Velero, la série manque : voir `VeleroScheduleNeverSucceeded`.

### VeleroScheduleNeverSucceeded
- **Signal** : un Schedule connu de Velero a été tenté (essai ou échec de validation) dans les 72 h et n'a aucune sauvegarde réussie, depuis au moins 30 min.
- **Première vérification** : `describe schedule <nom> -n velero`, puis `get backups -n velero` pour ce Schedule.
- **Notification** : aucune depuis PLT-759 (routage `null` dans Alertmanager). Le téléphone reçoit la règle Grafana Cloud `backup_failed_or_stale` (branches `velero-stale`, `velero-never-succeeded`, `velero-failed`), qui couvre aussi un ordonnanceur muet. Délais : réussite de plus de 48 h, puis 60 min ; Schedule sans aucun succès, 60 min après un essai raté (ou 48 h après sa création s'il n'est jamais tenté) ; arrêt du homelab : 30 min de garde au retour. La règle reste pour le diagnostic.
- **Action** : corriger la configuration du Schedule. Si le Schedule est obsolète, le retirer de Git.
- **Limites** : sans nouvel essai depuis 72 h, l'alerte s'éteint sans sauvegarde réussie. Velero absent : règle muette (voir `VeleroBackupNotRunRecently`).

### CNPGPluginBackupStale
- **Signal** : le dernier backup barman-cloud réussi d'un cluster CNPG est vieux de plus de 8 jours. C'est le plugin barman-cloud qui est mesuré, pas le collecteur natif de CNPG.
- **Première vérification** : `get scheduledbackups -A` pour le cluster concerné, puis `get jobs -A` et les logs du Job de sauvegarde.
- **Action** : corriger la cause de l'échec (accès R2, identifiants barman, ObjectStore) puis relancer une sauvegarde (`ScheduledBackup` en `method: plugin`). La reprise se prouve par une restauration : [pg-shared-app-restore-drill.md](pg-shared-app-restore-drill.md).

### CNPGPluginBackupFailed
- **Signal** : le dernier backup barman-cloud a échoué alors qu'un backup réussi plus ancien existe : l'échec est plus récent que le succès.
- **Première vérification** : `get scheduledbackups -A`, puis `logs` du Job de sauvegarde correspondant.
- **Action** : corriger la cause de l'échec et relancer une sauvegarde : l'alerte s'éteint au prochain succès. Ne pas ignorer l'échec : le dernier backup encore restaurable reste l'ancien.

### PGReplication
- **Signal** : le standby d'un cluster CNPG a plus de 300 s (5 min) de retard sur le primaire.
- **Première vérification** : `get pods -n <ns> -l cnpg.io/cluster=<cluster>` pour localiser le standby, puis ses logs (section replication).
- **Action** : vérifier le réseau primaire↔standby et la position WAL. Ne pas redémarrer le primaire sans avoir vérifié la reprise du standby.

### LastFailedArchiveTime
- **Signal** : l'archivage WAL a échoué plus récemment qu'il n'a réussi (écart supérieur à 1 s) : les WAL s'accumulent sur le primaire. Cette alerte locale est `warning` (non notifiée). Le même état arrive sur le téléphone par la branche `cnpg-wal-failing` de la règle Grafana Cloud `backup_failed_or_stale` : voir [alert-rules.tf](https://github.com/SmadjaPaul/homelab-infra/blob/main/terraform/grafana-cloud/alert-rules.tf) (homelab-infra).
- **Première vérification** (lecture seule, homelab, depuis un clone de homelab-infra ; `<cluster>` = nom du pod sans son suffixe `-N`) :
  1. `just kubectl describe clusters.postgresql.cnpg.io <cluster> -n <ns>` : condition `ContinuousArchiving` (raison, message) et primaire courant.
  2. `just kubectl get --raw '/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=cnpg_pg_stat_archiver_last_failed_time-cnpg_pg_stat_archiver_last_archived_time'` : un écart supérieur à 1 désigne le pod en échec.
  3. `just kubectl logs -n <ns> <pod-primaire> --all-containers --since=2h` : erreurs d'archivage WAL.
- **Action** : rétablir l'accès à l'ObjectStore R2 et vérifier l'espace du PVC du primaire : sans archivage, le primaire sature.

### ReplicaFailingReplication
- **Signal** : un réplica CNPG est en recovery alors que son receveur WAL n'est pas monté : la réplication est rompue.
- **Première vérification** : `get pods -n <ns> -l cnpg.io/cluster=<cluster>` et les logs du pod standby.
- **Action** : corriger la cause (réseau primaire↔standby, slot de réplication, stockage). La réplication repart seule quand le receveur WAL remonte.

### PgSharedHomelabDumpFailed
- **Signal** : le Job de dump logique de `pg-shared-homelab` a échoué.
- **Première vérification** : `get jobs -n databases` puis `logs job/<job> -n databases`.
- **Action** : corriger la cause (connexion, droits, place disponible) et relancer le Job depuis le CronJob. Le dump logique est une copie lisible : la reprise reste la sauvegarde barman-cloud.

### PgSharedHomelabDumpStale
- **Signal** : aucun dump logique réussi de `pg-shared-homelab` depuis 36 h, ou aucun depuis la création du CronJob.
- **Première vérification** : `get cronjob pg-shared-homelab-dump -n databases` (date de dernière réussite) puis `get jobs -n databases`.
- **Action** : relancer le CronJob et corriger la cause. Une copie lisible qui ne se renouvelle plus ne prouve plus rien sur les données applicatives.

### HaMcpTokenRotateFailed
- **Signal** : le Job de rotation du jeton Home Assistant de l'agent `ha-mcp` a échoué.
- **Première vérification** : `get jobs -n home-assistant` puis `logs job/<job> -n home-assistant`.
- **Action** : corriger la cause (API Home Assistant injoignable, droits sur le Secret) et relancer le Job. Le script conserve le jeton courant et le précédent : un échec isolé est sans effet immédiat.

### HaMcpTokenRotateStale
- **Signal** : aucune rotation réussie du jeton `ha-mcp` depuis 15 jours, alors que le jeton courant expire 30 jours après sa création.
- **Première vérification** : `get cronjob ha-mcp-token-rotate -n home-assistant` (date de dernière réussite) puis `get jobs -n home-assistant`.
- **Action** : relancer la rotation avant l'expiration. La marge est de 15 jours : une semaine perdue reste tolérable, deux semaines font expirer le jeton.

### HaReconcilerTokenExpiring
- **Signal** : l'échéance déclarée du jeton long-lived Home Assistant de l'utilisateur `reconciler` (21/02/2027) est à moins de 30 jours. L'alerte s'arme le 22/01/2027 et reste active tant que le jeton n'est pas renouvelé.
- **Première vérification** : `bash scripts/kubectl-ro.sh get prometheusrule home-assistant-token-expiry -n monitoring` (la règle est-elle chargée ?), puis le registre des jetons Maison ([maison-token-registry.md](maison-token-registry.md), entrée `ha-reconciler`) : l'échéance inscrite est-elle toujours le 21/02/2027 ? La fiche Atlas ([home-assistant-as-code.md](https://github.com/SmadjaPaul/Atlas/blob/main/docs/capabilities/livraison/home-assistant-as-code.md)) porte la procédure de renouvellement. Aucune valeur de jeton ne se lit dans ce dépôt.
- **Action** : renouveler le jeton selon la procédure de la fiche Atlas (aucune valeur dans Git, dans le chat ni dans un ticket), puis mettre à jour la date d'échéance dans `k8s/infrastructure/monitoring/prometheus-stack/home-assistant-token-rules.yaml` : l'alerte ne s'éteint que lorsque la date déclarée a changé.

### HubbleCertificatesExpiring
- **Signal** : le Secret `hubble-server-certs` a plus de 335 jours. Les certificats Hubble durent 365 jours et Git ne les renouvelle plus.
- **Première vérification** : `just kubectl -n kube-system logs deploy/hubble-relay --since=1h` depuis `homelab-infra` : une erreur `certificate has expired` veut dire que l'échéance est passée.
- **Action** : supprimer les trois Secrets **en une seule commande**, jamais un seul : `just kubectl -n kube-system delete secret cilium-ca hubble-server-certs hubble-relay-client-certs`, puis synchroniser `infra-network`. La date de création repart à zéro et l'alerte s'éteint.

### MaHomeAssistantTokenExpiring
- **Signal** : l'échéance déclarée du jeton long-lived Music Assistant gardé par l'entrée `music_assistant` de Home Assistant (24/11/2027) est à moins de 30 jours. L'alerte s'arme le 25/10/2027 et reste active tant que le jeton n'est pas renouvelé, y compris après l'échéance (voulu) : passé le 24/11/2027, traiter le jeton comme expiré et renouveler sans attendre.
- **Première vérification** : `bash scripts/kubectl-ro.sh get prometheusrule token-deadlines -n monitoring` (la règle est-elle chargée ?), puis `python3 -I scripts/token-deadlines.py` : l'instance `ma-ha-token` doit rendre `status=REMINDER_SET`, sinon le registre et la règle divergent.
- **Action** (geste de Paul, coupure de la musique dans HA ; lu dans le code, non rejoué) : HA n'ouvre pas de réauthentification tant que son jeton est accepté. Avec un jeton MA administrateur, repérer par `auth/tokens` (`user_id` de `svc-home-assistant`) le ou les jetons « Home Assistant » et les révoquer (`auth/token/revoke`), exception voulue à « À ne pas faire » ; recharger l'entrée `music_assistant`, puis, quand `flow list` montre le flux `reauth`, le terminer ([music-assistant-reconcile.md](../runbooks/music-assistant-reconcile.md)). Sans flux `reauth`, ne pas supprimer l'entrée. Ensuite, mettre à jour la date déclarée dans `k8s/infrastructure/monitoring/prometheus-stack/token-deadlines.json` et l'epoch de la règle : l'alerte ne s'éteint que lorsque la date a changé.

### ConsoReleveMissing
- **Signal** : le relevé quotidien de consommation d'une application (`app` : `immich` ou `rakazo`) a plus de 26 h.
- **Première vérification** : `bash scripts/kubectl-ro.sh get jobs -n immich` (ou `-n databases` pour Rakazo) : le Job `<app>-conso-releve` a-t-il réussi ? Puis les `logs` du pod PostgreSQL, en cherchant `Error collecting user query`.
- **Action** : corriger dans Git la fonction `conso.releve()` si l'application a changé une colonne lue, puis attendre la fenêtre suivante (05:00 UTC). Détail : [conso-par-personne.md](../platform/conso-par-personne.md).

### OptioAgentVolumesNearlyFull
- **Signal** : au moins 75 % des PVC du quota de volumes du namespace `optio` sont pris depuis 30 min : un nouvel agent ne pourra plus démarrer.
- **Première vérification** : `get resourcequota optio-agents -n optio -o yaml` (`used`/`hard`), puis `get pvc -n optio` et `get statefulsets -n optio -l managed-by=optio`.
- **Action** : libérer les volumes des agents inactifs (PVC orphelins : `scripts/optio/orphan-pvc-janitor.sh`, voir [optio-entretien.md](optio-entretien.md)). Ne pas relever le quota pour masquer une fuite. Détail : [optio-alerts.md](optio-alerts.md).

### OptioOrphanAgentVolumes
- **Signal** : au moins un PVC `home-` ou `workspace-optio-repo-<hash>-0` du namespace `optio` n'a plus de StatefulSet depuis 48 h (PLT-661 : les volumes survivent à leur StatefulSet). Ne sonne que si le quota de volumes est pris à 75 % ou plus : les 48 h ne courent qu'une fois ce seuil atteint.
- **Première vérification** : journal du CronJob `optio-volume-scan` (simulation quotidienne : une ligne `WOULD_DELETE` ou `SKIP reason=…` par orphelin).
- **Action** : `SKIP unpushed_work_or_unreadable` = du travail Git non poussé, ou illisible, est sur le volume : le récupérer d'abord (voir [optio-entretien.md](optio-entretien.md)). Sinon `bash scripts/optio/orphan-pvc-janitor.sh --apply <statefulset> <empreinte>` avec une identité admin (D-2026-12-07-06), une instance à la fois, une fois remplies les conditions de [optio-entretien.md](optio-entretien.md). Ne pas relever le quota. Détail : [optio-alerts.md](optio-alerts.md).

### OptioAgentSlotsStuck
- **Signal** : les 12 places du quota de pods de `optio` sont prises depuis 3 h : plus aucun agent ne démarre, Optio ne prend plus de ticket.
- **Première vérification** : `get pods -n optio` (qui tient une place, depuis quand), puis `get resourcequota optio-agent-pods -n optio -o yaml`.
- **Action** : libérer les pods d'agents bloqués. Détail : [optio-alerts.md](optio-alerts.md).

### OptioMaintenanceStale
- **Signal** : la maintenance Optio (`optio-secret-sync`) n'a pas réussi depuis plus d'une heure : ni la clef de la passerelle ni le nettoyage des volumes ne sont rafraîchis.
- **Première vérification** : `get cronjob optio-secret-sync -n optio -o yaml` (`lastScheduleTime`, `suspend`), `get jobs -n optio`, puis `logs job/<job> -n optio`.
- **Action** : relancer le CronJob et corriger la cause : c'est la cause amont des deux alertes ci-dessus. Détail : [optio-alerts.md](optio-alerts.md).

### MiniMaxQuotaWindowExhausted
- **Signal** : l'API officielle du forfait MiniMax Token Plan donne le statut 2 (épuisé) pour la fenêtre `window` (`5h` ou `weekly`) de la clé partagée de la Factory. L'heure de reset est dans l'annotation.
- **Première vérification** : [docs/operations/minimax-quota.md](minimax-quota.md) ; `minimax_quota_status`, `minimax_quota_end_time_ms` et `minimax_quota_usage_info` dans Prometheus.
- **Action** : aucune côté cluster. Fenêtre `5h` : les 429 `Token Plan usage limit has been reached` cessent au reset. Fenêtre `weekly` : réduire la consommation (voir PLT-603) ou attendre le reset hebdomadaire.

### MiniMaxQuotaWeeklyHigh
- **Signal** : la fenêtre hebdomadaire du forfait MiniMax est à 80 % ou plus. Le pourcentage exact est dans la description de l'alerte.
- **Première vérification** : [docs/operations/minimax-quota.md](minimax-quota.md) ; consommation par clé dans le tableau de bord Agentgateway.
- **Action** : lever le pied sur les lanes les plus gourmandes avant l'épuisement ; sinon rien.

### MiniMaxQuotaExporterDown
- **Signal** : `json_exporter` ne lit plus l'API `remains_percent` (scrape en échec 15 min, ou `base_resp.status_code` différent de 0 : 1016 clé invalide, 1003 refus).
- **Première vérification** : `bash scripts/kubectl-ro.sh -n agentgateway logs deploy/minimax-quota-exporter` ; la clé est `MINIMAX_API_KEY` du Secret `agentgateway-runtime` (ne jamais l'afficher).
- **Action** : 1016 : la clé Doppler `APP_MINIMAX_TOKEN_PLAN_API_KEY` est invalide, geste de Paul. Sinon vérifier la politique Cilium `minimax-quota-exporter` (egress `api.minimax.io:443`).

### IaPersonneQuotaEleve
- **Signal** : une personne (identifiant neutre `p-…`) a utilisé 80 % ou plus de son quota d'IA quotidien, sur 24 h glissantes. Le quota repart à 00:00 UTC : l'alerte peut additionner deux jours de quota, donc sonner sans qu'un jour atteigne 80 %.
- **Première vérification** : consommation depuis 00:00 UTC, dans Explore du Grafana local (fuseau UTC, plage « Today so far », requête instantanée) : `sum by (api_key) (increase(agentgateway_gen_ai_client_token_usage_sum{gen_ai_token_type=~"input|output"}[$__range]))`. Le panneau par clé du tableau de bord couvre 24 h glissantes. Niveaux dans [Accès IA par personne](../platform/acces-ia-par-personne.md#niveaux).
- **Action** : une seule fois, rien. Si plusieurs jours UTC dépassent chacun 80 %, monter le niveau de la personne par une PR (« Gestes » de la même page).

### NoWorkersConnected
- **Signal** : Authentik ne voit aucun worker depuis 10 min ; les tâches de fond (synchronisations, e-mails, blueprints) sont arrêtées.
- **Première vérification** : `bash scripts/kubectl-ro.sh get pods -n auth`, puis `logs` et `describe` du pod `authentik-worker`.
- **Action** : corriger la cause du pod arrêté dans Git (image, ressources, configuration) ou rétablir la base `authentik-postgresql-restored` s'il ne la joint pas.

### DisconnectedOutposts
- **Signal** : un outpost Authentik n'a aucune instance connectée depuis 30 min ; les applications protégées par cet outpost peuvent refuser l'accès.
- **Première vérification** : `bash scripts/kubectl-ro.sh get pods -n auth`, puis les `logs` de l'outpost nommé dans l'alerte et de `authentik-server`.
- **Action** : rétablir le pod ou sa liaison avec `authentik-server` par Git. Un outpost retiré volontairement se supprime aussi dans la configuration d'Authentik.

### FailedSystemTasks
- **Signal** : une tâche Authentik a échoué dans les 30 dernières minutes et déjà dans les 90 minutes d'avant. L'alerte s'éteint 30 min après la dernière erreur. Une tâche qui échoue une seule fois ne sonne pas ; une tâche qui échoue à tous ses essais peut sonner brièvement environ 30 min après le premier.
- **Première vérification** : `bash scripts/kubectl-ro.sh logs -n auth deploy/authentik-worker --since=2h`, en cherchant le nom `actor_name` de l'alerte.
- **Action** : corriger la cause de l'erreur (blueprint, source distante, envoi d'e-mail) dans Git, puis vérifier que la tâche réussit au passage suivant.

### OpencloudVolumeRemplissage
- **Signal** : l'espace Fichiers dépasse 70 % de son volume depuis une heure.
- **Première vérification** : `bash scripts/kubectl-ro.sh get pvc -n opencloud` ; place libre du disque `bulk` dans Longhorn.
- **Action** : ajouter 200 Gio à `k8s/optional/opencloud/pvc.yaml` par PR, puis synchroniser. L'agrandissement se fait en ligne ; un volume ne se réduit jamais.

### OpencloudArrete
- **Signal** : aucun pod prêt depuis 90 minutes. La sauvegarde de nuit arrête le service une heure au plus, plus la lecture des attributs étendus. Cette lecture n'a pas de délai propre : si elle dépasse 30 minutes, l'alerte sonne pendant une sauvegarde normale.
- **Première vérification** : `bash scripts/kubectl-ro.sh get deploy,pods,jobs -n opencloud`, puis les `logs` du Job `opencloud-restic-backup-*`.
- **Action** : Deployment à 0 et aucun Job en cours : le remettre à 1 ([opencloud.md](opencloud.md), « Relancer »). Pod en erreur : corriger dans Git.
