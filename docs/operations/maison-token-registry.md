# Registre secret-free des jetons du chantier Maison (PRD-204)

Le chantier Maison relie Home Assistant, Music Assistant, Polyfin et l'agent
`agent-maison`. Ses identifiants vivent ailleurs : une clé Doppler, un Secret
Kubernetes, une ligne de configuration d'une application. Ce registre les
réunit **sans valeur** : un nom, un propriétaire, un emplacement logique, une
échéance, un mode de renouvellement. Aucune valeur de jeton n'y figure, ni dans
le texte ni dans le tableau ; le contrat CI
(`tests/harness/maison-token-registry-test.sh`) refuse un registre qui en
porterait une, et refuse aussi une entrée incomplète.

Le registre ne remplace pas la fiche de capacité Atlas
(`home-assistant-as-code`) : il porte les dates et les modes de renouvellement,
elle porte la procédure complète.

## Dates : déclarées ou relues

- `Échéance déclarée` : la date que l'émetteur a donnée à l'émission, ou la
  règle de durée qu'il applique (`30 j après la création`). Elle n'a pas été
  observée : c'est ce que l'émetteur a annoncé.
- `Échéance relue` : la date lue dans le système vivant. Elle vaut preuve
  d'état à cet instant et périme ensuite.
- `Relecture le` : la date de cette lecture.

Une ligne qui porte `non relue` dit une chose vérifiée : la date n'a pas été
relue. Ce n'est pas une omission, c'est le niveau de preuve atteint.

Le registre est ouvert le 2026-12-14 avec des dates **déclarées** seulement :
l'agent qui l'a écrit n'avait pas accès au cluster. Une relecture se fait par
l'identité `agent-operator` ou par le job qui porte le jeton, jamais par la
console d'administration d'un fournisseur : une console d'administration déclare
une date au même titre qu'une émission.

## Registre

| Entrée | Propriétaire | Emplacement logique | Échéance déclarée | Échéance relue | Relecture le | Renouvellement | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `ha-reconciler` — jeton long-lived Home Assistant de l'utilisateur `reconciler` | Paul (instance Home Assistant) | Instance Home Assistant (PVC `/config`, namespace `home-assistant`) ; le jeton d'usage n'en sort pas | 2027-02-21 | non relue | non relue | Manuel : émission dans l'interface Home Assistant, puis mise à jour de la date dans `home-assistant-token-rules.yaml` : l'alerte ne s'éteint que si la date change | PRD-137 ; `k8s/infrastructure/monitoring/prometheus-stack/home-assistant-token-rules.yaml` ; `docs/operations/alert-runbooks.md` |
| `ha-agent-maison` — jeton long-lived Home Assistant de l'utilisateur `agent-maison` (sans droit administrateur) | kube-ops (CronJob de rotation) | Secret `ha-mcp-token` (namespace `home-assistant`), recopié par l'ExternalSecret `mcp-gateway-ha` (namespace `mcp-gateway`) ; le jeton d'usage reste dans l'instance Home Assistant | 30 j après la création | non relue | non relue | Automatique : CronJob `ha-mcp-token-rotate` (dimanche 04:00, Europe/Paris) ; l'ancien jeton est conservé, une rotation manquée reste sans effet immédiat | PRD-80 ; `k8s/applications/automation/hassio/ha-mcp-token-rotate.yaml` |
| `ma-svc-ma-reconcile` — jeton administrateur Music Assistant du compte `svc-ma-reconcile` | Paul (créé une fois, hors Git) | Secret Kubernetes natif `ma-reconcile-token` (namespace `music-assistant`, clé `token`) ; ni Git ni Doppler | aucune | non relue | non relue | Aucun : le jeton est créé une fois et n'est jamais roté ; il ne quitte pas le cluster | PRD-84 ; `docs/runbooks/music-assistant-reconcile.md` |
| `ma-svc-home-assistant` — jeton long-lived Music Assistant de `svc-home-assistant` (rôle `service`), émis par le réconciliateur | kube-ops (réconciliateur Music Assistant) | Secret Kubernetes natif `ma-home-assistant-token` (namespace `music-assistant`, clé `token`) | 1 an après l'émission | non relue | non relue | Automatique : `ma-reconcile-apply` réémet le jeton s'il est absent, refusé (401) ou à moins de 30 jours de l'expiration | PRD-84 ; `docs/runbooks/music-assistant-reconcile.md` |
| `ma-token-home-assistant` — jeton long-lived Music Assistant détenu par Home Assistant (entrée `music_assistant`, jeton « Home Assistant ») | Paul (procédure de l'agent, plugin `homelab-ops`) | Instance Home Assistant (entrée `music_assistant`) ; côté Music Assistant, jeton « Home Assistant » du compte `svc-home-assistant` | 1 an après la création | non relue | non relue | Manuel : reauthentification de l'entrée par Home Assistant (entrée créée le 24/11/2026, réauthentification attendue vers 11/2027) ; ne pas révoquer le jeton dans Music Assistant, l'intégration perdrait l'accès | PRD-100, PRD-103 ; `docs/runbooks/music-assistant-reconcile.md` |
| `polyfin-svc-music-assistant` — mot de passe du compte Polyfin `svc-music-assistant` (sans droit administrateur) | homelab-infra (Paul) | Doppler `cluster/prd`, clé `APP_MA_POLYFIN_PASSWORD`, lue par l'ExternalSecret `ma-reconcile` (namespace `music-assistant`) ; lue hors cluster par le provider Polyfin (ARC) | aucune | non relue | non relue | Manuel : rotation dans Doppler `cluster/prd`, puis Argo (ExternalSecret `refreshInterval: 1h`) | PRD-85 ; `k8s/applications/automation/music-assistant/reconcile/external-secret.yaml` |
| `polyfin-secret-key` — clé de secret applicative Polyfin | homelab-infra (Paul) | Doppler `cluster/prd`, clé `APP_POLYFIN_SECRET_KEY`, lue par l'ExternalSecret `polyfin-bootstrap` (namespace `media`) | aucune | non relue | non relue | Manuel : rotation dans Doppler `cluster/prd`, puis Argo | `k8s/applications/media/polyfin/external-secret.yaml` |
| `hassio-oidc-client-secret` — secret client OIDC de Home Assistant (Authentik) | Paul (Authentik et Home Assistant) | Doppler `cluster/prd`, clé `APP_HASSIO_OAUTH_CLIENT_SECRET`, lue par l'ExternalSecret `hassio-secrets` (namespace `home-assistant`, clé `ha_oidc_client_secret`) | aucune | non relue | non relue | Manuel : rotation coordonnée du client OIDC Authentik et de Home Assistant | `k8s/applications/automation/hassio/external-secret.yaml` |
| `hassio-secrets-bundle` — groupe de secrets Home Assistant (`secrets.yaml`) | Paul | Doppler `cluster/prd`, clé `APP_HASSIO_SECRETS`, lue par l'ExternalSecret `hassio-secrets` (namespace `home-assistant`, clé `secrets.yaml`) | aucune | non relue | non relue | Manuel : rotation dans Doppler `cluster/prd`, puis Argo | `k8s/applications/automation/hassio/config/secrets.yaml` |
| `polyfin-oidc-client-secret` — secret client OIDC du fournisseur d'identité Polyfin | Paul (Authentik et Polyfin ; Polyfin est géré par OpenTofu dans homelab-infra) | Doppler `cluster/prd`, clé `APP_POLYFIN_OIDC_CLIENT_SECRET`, lue par l'ExternalSecret `authentik-blueprint-polyfin` (namespace `auth`) ; la même clé est lue par le serveur Polyfin, hors cluster | aucune | non relue | non relue | Manuel : rotation coordonnée du client OIDC Authentik et du fournisseur d'identité Polyfin | `k8s/infrastructure/auth/authentik/extra/polyfin-oidc-externalsecret.yaml` ; `k8s/applications/media/polyfin/README.md` |

## Ce que le registre ne porte pas

- aucune valeur de jeton, de secret ou de mot de passe : le registre ne porte
  que des noms, des emplacements et des dates ;
- aucun identifiant de client : un identifiant public n'est pas un secret ;
- les identifiants générés par CNPG (base, sauvegarde) et les clés R2 de la
  chaîne de sauvegarde : ils ont un autre propriétaire et un autre cycle de vie,
  décrits dans `docs/operations/cnpg-cluster-inventory.md` et dans
  `docs/operations/plt-286-restic-backups.md`.

## Mise à jour

1. Modifier la ligne du registre (jamais de valeur : le registre est sans
   valeur) et, si une échéance change, la règle d'alerte qui l'arme.
2. Rejouer le contrat : `bash tests/harness/maison-token-registry-test.sh`.
   Il refuse une ligne incomplète, une date relue sans sa date de relecture,
   une valeur, une échéance contredite par la règle d'alerte, un identifiant du
   chantier absent du registre, et un runbook d'alerte qui ne renvoie plus
   vers ce registre.
3. Une relecture se prouve au runtime : elle se fait avec l'identité
   `agent-operator` (`scripts/kubectl-ro.sh`) ou par le job qui porte le jeton
   (`ma-reconcile-plan` pour Music Assistant), jamais avec l'identité
   opérateur ni par une console d'administration ; puis on inscrit la date
   relue et la date de la relecture.
4. Une entrée nouvelle passe par le même chemin : le registre est la liste des
   jetons du chantier, pas une sélection.

## Portée

Le registre couvre le chantier Maison : Home Assistant, Music Assistant,
Polyfin et l'agent `agent-maison`. Les autres applications du homelab ont
d'autres propriétaires et d'autres cycles de vie ; elles n'y ont pas d'entrée.
