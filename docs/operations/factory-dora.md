# Indicateurs DORA de la factory (PLT-578)

Le collecteur `k8s/infrastructure/monitoring/factory-dora` calcule et expose les six indicateurs DORA de la factory,
plus le coût par ticket réussi, sur une fenêtre glissante de sept jours. Ils sont affichés dans le tableau Grafana
« Factory Optio » (UID `factory-optio`, dossier « 40 — Software Factory »), panneaux 9 à 14.

## Sources

| Source | Ce qu'on y lit | Accès |
| --- | --- | --- |
| Linear | les tickets livrés (état `completed`), leur dépôt et leur horodatage de fin | clé `LINEAR_API_KEY` (ExternalSecret `factory-dora`) |
| Argo CD | les déploiements (historique de synchronisation) et le dépôt de chaque Application | jeton `ARGOCD_API_TOKEN` (ExternalSecret `factory-dora`) |
| Prometheus | les échecs de synchronisation, la santé dégradée et le coût Optio de la fenêtre | API Prometheus du namespace `monitoring`, en lecture seule |

Les trois sources sont en lecture seule : le collecteur n'écrit ni sur Linear, ni sur Argo CD, ni dans le cluster. Il
n'expose aucun secret : les identifiants sont lus dans l'environnement et ne sont jamais journalisés.

Chaque collecte produit des événements au format `factory-event.v1` (specversion 1.0, type, source, id, time, subject,
datacontenttype, data). Un événement de ticket porte l'identifiant, l'état et le dépôt ; un événement de déploiement porte
l'Application, le dépôt et l'horodatage.

## Indicateurs

| Métrique | Panneau | Définition |
| --- | --- | --- |
| `factory_dora_deployment_frequency_per_day` | Deployment frequency (per day) | déploiements observés divisés par la longueur de la fenêtre |
| `factory_dora_lead_time_seconds` | Lead time for changes | médiane du délai entre la livraison d'un ticket et le déploiement qui le porte |
| `factory_dora_change_failure_rate` | Change failure rate | part des déploiements de la fenêtre qui se sont terminés sur une synchronisation en erreur |
| `factory_dora_time_to_restore_seconds` | Time to restore (MTTR) | médiane de la durée entre une application dégradée et la synchronisation qui la rétablit |
| `factory_dora_cost_per_successful_ticket_usd` | Cost per successful ticket | coût Optio de la fenêtre divisé par le nombre de tickets livrés |
| `factory_dora_first_pass_success_rate` | First-pass success rate | part des tickets livrés dont le dépôt a atteint le cluster en un seul déploiement |

Deux compteurs accompagnent les six valeurs : `factory_dora_successful_tickets` et `factory_dora_deployments`.
`factory_dora_window_days` rappelle la longueur de la fenêtre, `factory_dora_collector_up` dit si la dernière collecte a
réussi et `factory_dora_source_up_{linear,argocd,prometheus}` dit, pour chaque source, si elle a répondu.

## Règles de calcul

- Fenêtre : sept jours glissants, décalée à chaque collecte ; elle ne suit pas le sélecteur de temps du tableau Grafana.
- Attribution : un déploiement appartient à la livraison la plus récente du même dépôt, dans un délai maximal de 24 h
  après la livraison. Un déploiement n'est donc compté qu'une fois.
- Première passe : un ticket livré est « premier passage » si son dépôt n'a été déployé qu'une fois après la livraison
  avant la livraison suivante. Une seconde synchronisation du même dépôt est une reprise.
- Valeur non observée : la série est absente, jamais zéro. Le panneau affiche « No data ». Une source hors service ne
  fabrique pas de valeur : `factory_dora_source_up_<source>` vaut 0 et les indicateurs qui en dépendent disparaissent.
- Le coût est l'estimation Optio (`optio_task_cost_usd_sum`), pas une facture.

## Vérifier

Rejouer les fixtures, sans réseau et sans cluster :

```sh
bash tests/harness/factory-dora-test.sh          # attendu : FACTORY_DORA=PASS
```

Le contrat des manifestes, le branchement Argo et l'absence de secret dans la sortie sont couverts par ce test.

Dans le cluster, l'état de l'Application et la présence des séries :

```sh
just status-app infra-monitoring-factory-dora homelab
```

## Limites connues

- Le verdict de la CI n'est pas collecté : kube-ops n'a pas de credential GitHub dans le cluster. Le taux de réussite au
  premier passage est donc approché par le nombre de déploiements par dépôt livré, pas par le statut d'un check.
- Le délai de livraison est mesuré par rapport à la fin du ticket dans Linear, pas par rapport à l'heure du commit.
- La fenêtre est fixe (sept jours) : un incident vieux de plus de sept jours n'apparaît plus dans les indicateurs.
- La santé dégradée est lue dans Prometheus (`argocd_app_info`), qui ne connaît que l'état Argo CD et pas la santé
  applicative elle-même.

## Retour arrière

Revert de la PR : Argo CD retire l'Application `infra-monitoring-factory-dora` (elle ne porte pas de
`resources-finalizer`, `Prune=false` sur le sync : le retrait manuel des objets peut être nécessaire) et les six
panneaux du tableau « Factory Optio » redeviennent vides. Les autres indicateurs du tableau ne sont pas touchés.
