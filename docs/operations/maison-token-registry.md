# Registre secret-free des jetons du chantier Maison (PRD-204)

Le chantier Maison relie Home Assistant, Music Assistant, Polyfin et l'agent
`agent-maison`. Ce registre réunit, **sans valeur**, chaque jeton du chantier :
propriétaire, emplacement logique, échéance, mode de renouvellement. Le contrat
CI (`tests/harness/maison-token-registry-test.sh`) refuse un registre qui
porterait une valeur, et refuse une entrée incomplète. Il ne remplace pas la
fiche de capacité Atlas (`home-assistant-as-code`) : il porte les dates et les
modes de renouvellement, elle porte la procédure.

## Dates : déclarées ou relues

`Échéance déclarée` est la date donnée par l'émetteur (ou `aucune`), non
observée. `Règle d'échéance` est la règle de durée qu'il applique (`30 j après
la création`, ou `aucune`) : sans date d'émission, elle dit comment il calcule,
pas quand. `Échéance relue` est la date lue dans le système vivant, avec
`Relecture le`, sa date de lecture. `Source de la relecture` nomme l'objet
exact que cette lecture lit (Secret et clé, job qui porte le jeton, règle
d'alerte) : une relecture "runtime" sans source nommée n'est pas une relecture.
Une ligne ne porte qu'une des deux natures d'échéance ; `non relue` dit une
chose vérifiée, pas une omission. Le registre est ouvert le 2026-12-14 en dates
**déclarées** seulement : son auteur n'avait pas accès au cluster. Une relecture
se fait par l'identité `agent-operator` ou par le job qui porte le jeton, jamais
par une console de fournisseur : elle déclare une date comme une émission.

## Registre

| Entrée | Propriétaire | Emplacement logique | Échéance déclarée | Règle d'échéance | Échéance relue | Relecture le | Source de la relecture | Renouvellement | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `ha-reconciler` — jeton long-lived Home Assistant de l'utilisateur `reconciler` | Paul (instance Home Assistant) | Instance Home Assistant (PVC `/config`, namespace `home-assistant`) ; le jeton d'usage n'en sort pas | 2027-02-21 | aucune | non relue | non relue | Règle d'alerte `home-assistant-token-expiry` (date déclarée, aucune métrique ne la publie) | Manuel : émission dans l'interface Home Assistant, puis mise à jour de la date dans `home-assistant-token-rules.yaml` : l'alerte ne s'éteint que si la date change | PRD-137 ; `k8s/infrastructure/monitoring/prometheus-stack/home-assistant-token-rules.yaml` ; `docs/operations/alert-runbooks.md` |
| `ha-agent-maison` — jeton long-lived Home Assistant de l'utilisateur `agent-maison` (sans droit administrateur) | kube-ops (CronJob de rotation) | Secret `ha-mcp-token` (namespace `home-assistant`, clé `token`), recopié par l'ExternalSecret `mcp-gateway-ha` (namespace `mcp-gateway`) ; le jeton d'usage reste dans l'instance Home Assistant | aucune | 30 j après la création | non relue | non relue | Job `ha-mcp-token-rotate` (Secret `ha-mcp-token`, clé `token`) | Automatique : CronJob `ha-mcp-token-rotate` (dimanche 04:00, Europe/Paris) ; l'ancien jeton est conservé, une rotation manquée reste sans effet immédiat | PRD-80 ; `k8s/applications/automation/hassio/ha-mcp-token-rotate.yaml` |
| `ma-svc-ma-reconcile` — jeton administrateur Music Assistant du compte `svc-ma-reconcile` | Paul (créé une fois, hors Git) | Secret Kubernetes natif `ma-reconcile-token` (namespace `music-assistant`, clé `token`) ; ni Git ni Doppler | aucune | aucune | non relue | non relue | Job `ma-reconcile-plan` (Secret `ma-reconcile-token`, clé `token`) | Aucun : le jeton est créé une fois et n'est jamais roté ; il ne quitte pas le cluster | PRD-84 ; `docs/runbooks/music-assistant-reconcile.md` |
| `ma-svc-home-assistant` — jeton long-lived Music Assistant de `svc-home-assistant` (rôle `service`), émis par le réconciliateur | kube-ops (réconciliateur Music Assistant) | Secret Kubernetes natif `ma-home-assistant-token` (namespace `music-assistant`, clé `token`) | aucune | 1 an après l'émission | non relue | non relue | Job `ma-reconcile-plan` (Secret `ma-home-assistant-token`, clé `token`) | Automatique : `ma-reconcile-apply` réémet le jeton s'il est absent, refusé (401) ou à moins de 30 jours de l'expiration | PRD-84 ; `docs/runbooks/music-assistant-reconcile.md` |
| `ma-token-home-assistant` — jeton long-lived Music Assistant détenu par Home Assistant (entrée `music_assistant`) | Paul (procédure de l'agent, plugin `homelab-ops`) | Instance Home Assistant (entrée `music_assistant`) ; côté Music Assistant, jeton « Home Assistant » du compte `svc-home-assistant` | aucune | 1 an après la création | non relue | non relue | Job `ma-reconcile-plan` (entrée `music_assistant`) | Manuel : reauthentification de l'entrée par Home Assistant (entrée créée le 24/11/2026, réauthentification attendue vers 11/2027) ; ne pas révoquer le jeton dans Music Assistant, l'intégration perdrait l'accès | PRD-100, PRD-103 ; `docs/runbooks/music-assistant-reconcile.md` |
| `polyfin-svc-music-assistant` — mot de passe du compte Polyfin `svc-music-assistant` (sans droit administrateur) | homelab-infra (Paul) | Doppler `cluster/prd`, clé `APP_MA_POLYFIN_PASSWORD`, lue par l'ExternalSecret `ma-reconcile` (namespace `music-assistant`) ; lue hors cluster par le provider Polyfin (ARC) | aucune | aucune | non relue | non relue | Secret `ma-reconcile` (namespace `music-assistant`, clé `APP_MA_POLYFIN_PASSWORD`) | Manuel : rotation dans Doppler `cluster/prd`, puis Argo (ExternalSecret `refreshInterval: 1h`) | PRD-85 ; `k8s/applications/automation/music-assistant/reconcile/external-secret.yaml` |
| `polyfin-secret-key` — clé de secret applicative Polyfin | homelab-infra (Paul) | Doppler `cluster/prd`, clé `APP_POLYFIN_SECRET_KEY`, lue par l'ExternalSecret `polyfin-bootstrap` (namespace `media`, clé `POLYFIN_SECRET_KEY`) | aucune | aucune | non relue | non relue | Secret `polyfin-bootstrap` (namespace `media`, clé `POLYFIN_SECRET_KEY`) | Manuel : rotation dans Doppler `cluster/prd`, puis Argo | `k8s/applications/media/polyfin/external-secret.yaml` |
| `hassio-oidc-client-secret` — secret client OIDC de Home Assistant (Authentik), et le bundle `secrets.yaml` que l'ExternalSecret en dérive | Paul (Authentik et Home Assistant) | Doppler `cluster/prd`, clé `APP_HASSIO_OAUTH_CLIENT_SECRET`, lue par l'ExternalSecret `hassio-secrets` (namespace `home-assistant`), qui écrit le Secret `hassio-secrets` (clé `secrets.yaml`, template) avec les deux entrées OIDC `ha_oidc_client_id` et `ha_oidc_client_secret` | aucune | aucune | non relue | non relue | Secret `hassio-secrets` (namespace `home-assistant`, clés `ha_oidc_client_id` et `ha_oidc_client_secret`) | Manuel : rotation coordonnée du client OIDC Authentik et de Home Assistant ; l'entrée `ha_oidc_client_id` est publique et ne se rote pas | `k8s/applications/automation/hassio/external-secret.yaml` |
| `polyfin-oidc-client-secret` — secret client OIDC du fournisseur d'identité Polyfin | Paul (Authentik et Polyfin ; Polyfin est géré par OpenTofu dans homelab-infra) | Doppler `cluster/prd`, clé `APP_POLYFIN_OIDC_CLIENT_SECRET`, lue par l'ExternalSecret `authentik-blueprint-polyfin` (namespace `auth`) ; la même clé est lue par le serveur Polyfin, hors cluster | aucune | aucune | non relue | non relue | Secret `authentik-blueprint-polyfin` (namespace `auth`, clé `POLYFIN_OIDC_CLIENT_SECRET`) | Manuel : rotation coordonnée du client OIDC Authentik et du fournisseur d'identité Polyfin | `k8s/infrastructure/auth/authentik/extra/polyfin-oidc-externalsecret.yaml` ; `k8s/applications/media/polyfin/README.md` |

## Ce que le registre ne porte pas

Aucune valeur de jeton, de secret ou de mot de passe ; aucune valeur
d'identifiant de client, un identifiant public n'étant pas un secret. Les
identifiants CNPG (base, sauvegarde) et les clés R2 de la chaîne de sauvegarde
ont un autre propriétaire et un autre cycle de vie
(`docs/operations/cnpg-cluster-inventory.md`,
`docs/operations/plt-286-restic-backups.md`). Le contrat exclut nommément :
`APP_HASSIO_OAUTH_CLIENT_ID` (identifiant de client public),
`R2_CNPG_WRITER_ACCESS_KEY_ID`, `R2_CNPG_WRITER_SECRET_ACCESS_KEY` et
`R2_S3_ENDPOINT` (chaîne de sauvegarde), `polyfin-cnpg-r2-credentials` et
`polyfin-db-app` (Secrets CNPG). Toute autre credential du périmètre doit
figurer au registre : une exclusion absente fait échouer le contrat. Les autres
applications ont d'autres propriétaires et n'y ont pas d'entrée.

## Périmètre de collecte

Le contrat lit les manifestes de ce périmètre et collecte, dans chaque document
retenu, les identifiants de credential que le document déclare : clé Doppler
d'un `remoteRef`, clé d'un Secret (`secretKey`), nom du Secret cible d'un
`ExternalSecret`, nom d'un Secret monté (`secretName`) ou référencé
(`secretKeyRef`, `secretRef`, `envFrom`). Une référence qui porte une clé est
collectée avec elle : une clé secrète absente des `remoteRef` compte autant
qu'une autre. Tout identifiant collecté doit figurer au registre, sauf
exclusion nommée plus haut. Le registre déclare le périmètre que le contrat
compare à celui qu'il explore (une dérive est refusée) :

- `k8s/applications/automation/hassio` : `*`
- `k8s/applications/automation/music-assistant` : `*`
- `k8s/applications/media/polyfin` : `*`
- `k8s/applications/platform/mcp-gateway` : `mcp-gateway-ha*`
- `k8s/infrastructure/auth/authentik/extra` : `authentik-blueprint-polyfin*`

`*` = tous les documents de l'arbre ; sinon, motif sur `metadata.name`. Les deux
derniers arbres sont des applications partagées, dont seule la part du chantier
est retenue (jeton Home Assistant recopié dans `mcp-gateway`, client OIDC
Polyfin dans Authentik).

## Mise à jour

1. Modifier la ligne du registre (jamais de valeur) et, si une échéance change,
   la règle d'alerte qui l'arme.
2. Rejouer le contrat : `bash tests/harness/maison-token-registry-test.sh`. Il
   refuse une ligne incomplète, une date relue sans sa date de relecture, une
   valeur, une échéance contredite par la règle d'alerte, un identifiant du
   chantier absent du registre, une clé de Secret lue par un workload et absente
   du registre, une clé citée que les manifestes ne déclarent pas, un périmètre
   qui dérive, et un runbook d'alerte qui ne renvoie plus vers ce registre.
3. Le refus de valeur porte sur les formes qu'un secret prend : clé privée,
   jeton de forge, JWT, chaîne hexadécimale longue, UUID, chaîne mixed-case
   avec chiffre, mot de passe long à forte entropie. Une valeur collée dans une
   forme hors de ces signatures peut passer : le filet réel est `gitleaks`,
   qui joue sur chaque PR.
4. Une relecture se prouve au runtime, à la source que la colonne « Source de
   la relecture » nomme : l'identité `agent-operator` (`scripts/kubectl-ro.sh`) ou
   le job qui porte le jeton, jamais l'identité opérateur ni une console
   d'administration ; puis on inscrit la date relue et la date de la relecture.
5. Une entrée nouvelle passe par le même chemin : le registre est la liste des
   jetons du chantier, pas une sélection.
