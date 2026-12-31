# Registre secret-free des jetons du chantier Maison (PRD-204)

Le chantier Maison relie Home Assistant, Music Assistant, Polyfin et l'agent
`agent-maison`. Ce registre réunit, **sans valeur**, chaque jeton du chantier :
propriétaire, emplacement logique, échéance, mode de renouvellement. Le contrat
CI refuse un registre qui porterait une valeur ou une entrée incomplète. Il ne
remplace pas la fiche Atlas (`home-assistant-as-code`) : il porte les dates.

## Dates : déclarées ou relues

`Échéance déclarée` est la date donnée par l'émetteur (ou `aucune`), non
observée. `Règle d'échéance` est la règle de durée qu'il applique (`30 j après
la création`, ou `aucune`) : sans date d'émission, elle dit comment il calcule,
pas quand. `Échéance relue` est la date lue dans le système vivant, avec
`Relecture le`, sa date de lecture. `Source de la relecture` nomme l'objet exact
que cette lecture lit, en `Secret::clé` ou en job : une relecture "runtime" sans
source nommée n'est pas une relecture. Sur une ligne `non relue`, elle dit où lire et ne prouve rien. Une ligne ne porte qu'une des deux
natures d'échéance ; `non relue` dit une chose vérifiée, pas une omission. Le
registre est ouvert le 2026-12-14 en dates **déclarées** (pas d'accès au cluster).

## Registre

| Entrée | Propriétaire | Emplacement logique | Échéance déclarée | Règle d'échéance | Échéance relue | Relecture le | Source de la relecture | Renouvellement | Preuve |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `ha-reconciler` — jeton long-lived Home Assistant de l'utilisateur `reconciler` | Paul (instance Home Assistant) | Instance Home Assistant (PVC `/config`, namespace `home-assistant`) ; le jeton d'usage n'en sort pas | 2027-02-21 | aucune | non relue | non relue | Règle d'alerte `home-assistant-token-expiry` (date déclarée, aucune métrique ne la publie) | Manuel : émission dans l'interface Home Assistant, puis mise à jour de la date dans `home-assistant-token-rules.yaml` : l'alerte ne s'éteint que si la date change | PRD-137 ; `k8s/infrastructure/monitoring/prometheus-stack/home-assistant-token-rules.yaml` ; `docs/operations/alert-runbooks.md` |
| `ha-agent-maison` — jeton long-lived Home Assistant de l'utilisateur `agent-maison` (sans droit administrateur) | kube-ops (CronJob de rotation) | Secret `ha-mcp-token` (namespace `home-assistant`, clé `token`), recopié par l'ExternalSecret `mcp-gateway-ha` (namespace `mcp-gateway`) ; le jeton d'usage reste dans l'instance Home Assistant | aucune | 30 j après la création | non relue | non relue | `ha-mcp-token::token` — Job `ha-mcp-token-rotate` (Secret `ha-mcp-token`, namespace `home-assistant`) | Automatique : CronJob `ha-mcp-token-rotate` (dimanche 04:00, Europe/Paris) ; l'ancien jeton est conservé, une rotation manquée reste sans effet immédiat | PRD-80 ; `k8s/applications/automation/hassio/ha-mcp-token-rotate.yaml` |
| `ma-svc-ma-reconcile` — jeton administrateur Music Assistant du compte `svc-ma-reconcile` | Paul (créé une fois, hors Git) | Secret Kubernetes natif `ma-reconcile-token` (namespace `music-assistant`, clé `token`) ; ni Git ni Doppler | aucune | aucune | non relue | non relue | `ma-reconcile-token::token` — Job `ma-reconcile-plan` (Secret `ma-reconcile-token`, namespace `music-assistant`) | Aucun : le jeton est créé une fois et n'est jamais roté ; il ne quitte pas le cluster | PRD-84 ; `docs/runbooks/music-assistant-reconcile.md` |
| `ma-svc-home-assistant` — jeton long-lived Music Assistant de `svc-home-assistant` (rôle `service`), émis par le réconciliateur | kube-ops (réconciliateur Music Assistant) | Secret Kubernetes natif `ma-home-assistant-token` (namespace `music-assistant`, clé `token`) | aucune | 1 an après l'émission | non relue | non relue | `ma-home-assistant-token::token` — Job `ma-reconcile-plan` (Secret `ma-home-assistant-token`, namespace `music-assistant`) | Automatique : `ma-reconcile-apply` réémet le jeton s'il est absent, refusé (401) ou à moins de 30 jours de l'expiration | PRD-84 ; `docs/runbooks/music-assistant-reconcile.md` |
| `ma-token-home-assistant` — jeton long-lived Music Assistant détenu par Home Assistant (entrée `music_assistant`) | Paul (procédure de l'agent, plugin `homelab-ops`) | Instance Home Assistant (entrée `music_assistant`) ; côté Music Assistant, jeton « Home Assistant » du compte `svc-home-assistant` | aucune | 1 an après la création | non relue | non relue | Job `ma-reconcile-plan` (entrée `music_assistant`) | Manuel : reauthentification de l'entrée par Home Assistant (entrée créée le 24/11/2026, réauthentification attendue vers 11/2027) ; ne pas révoquer le jeton dans Music Assistant, l'intégration perdrait l'accès | PRD-100, PRD-103 ; `docs/runbooks/music-assistant-reconcile.md` |
| `polyfin-svc-music-assistant` — mot de passe du compte Polyfin `svc-music-assistant` (sans droit administrateur) | homelab-infra (Paul) | Doppler `cluster/prd`, clé `APP_MA_POLYFIN_PASSWORD`, lue par l'ExternalSecret `ma-reconcile` (namespace `music-assistant`) ; lue hors cluster par le provider Polyfin (ARC) | aucune | aucune | non relue | non relue | `ma-reconcile::APP_MA_POLYFIN_PASSWORD` — Secret `ma-reconcile` (namespace `music-assistant`) | Manuel : rotation dans Doppler `cluster/prd`, puis Argo (ExternalSecret `refreshInterval: 1h`) | PRD-85 ; `k8s/applications/automation/music-assistant/reconcile/external-secret.yaml` |
| `polyfin-secret-key` — clé de secret applicative Polyfin | homelab-infra (Paul) | Doppler `cluster/prd`, clé `APP_POLYFIN_SECRET_KEY`, lue par l'ExternalSecret `polyfin-bootstrap` (namespace `media`, clé `POLYFIN_SECRET_KEY`) | aucune | aucune | non relue | non relue | `polyfin-bootstrap::POLYFIN_SECRET_KEY` — Secret `polyfin-bootstrap` (namespace `media`) | Manuel : rotation dans Doppler `cluster/prd`, puis Argo | `k8s/applications/media/polyfin/external-secret.yaml` |
| `bookorbit-assistant-db` — mot de passe du rôle PostgreSQL borné `bookorbit_assistant` (tâche des clés des assistants) | Paul (kube-ops) | Secret généré dans le cluster (namespace `media`), ExternalSecret `bookorbit-assistant-db`, lu par la tâche `bookorbit-assistant` et par CNPG | aucune | aucune | non relue | non relue | `bookorbit-assistant-db::password` et `bookorbit-assistant-db::username` — Secret `bookorbit-assistant-db` (namespace `media`) | Manuel : supprimer le Secret, l'ExternalSecret le refait, CNPG recharge le rôle | `k8s/applications/media/bookorbit/assistant.yaml` |
| `bookorbit-assistant-seed` — graine des clés calculées pour les assistants (le traducteur ne la voit pas) | Paul (kube-ops) | Secret généré dans le cluster (namespace `media`), ExternalSecret `bookorbit-assistant-seed`, lu par la tâche `bookorbit-assistant` et, par le store `k8s-bookorbit`, par la passerelle MCP | aucune | aucune | non relue | non relue | `bookorbit-assistant-seed::seed` — Secret `bookorbit-assistant-seed` (namespace `media`) | Manuel : supprimer le Secret ; les clés sont remplacées à la passerelle suivante | `k8s/applications/media/bookorbit/assistant.yaml` |
| `bookorbit-postgresql-ca` — certificat de l'autorité de la base BookOrbit (public), monté par la tâche pour `verify-full` | Paul (kube-ops) | Secret CNPG `bookorbit-postgresql-ca` (namespace `media`), monté en lecture seule par les tâches `bookorbit-assistant` | aucune | aucune | non relue | non relue | `bookorbit-postgresql-ca::ca.crt` — Secret `bookorbit-postgresql-ca` (namespace `media`) | Aucun : renouvelé par CNPG | `k8s/applications/media/bookorbit/assistant.yaml` |
| `polyfin-assistant-db` — mot de passe du rôle PostgreSQL borné `polyfin_assistant` (tâche des clés des assistants) | Paul (kube-ops) | Secret généré dans le cluster (namespace `media`), ExternalSecret `polyfin-assistant-db`, lu par la tâche `polyfin-assistant` et par CNPG | aucune | aucune | non relue | non relue | `polyfin-assistant-db::password` et `polyfin-assistant-db::username` — Secret `polyfin-assistant-db` (namespace `media`) | Manuel : supprimer le Secret, l'ExternalSecret le refait, CNPG recharge le rôle | `k8s/applications/media/polyfin/assistant.yaml` |
| `polyfin-assistant-seed` — graine des mots de passe d'application calculés pour les assistants | Paul (kube-ops) | Secret généré dans le cluster (namespace `media`), ExternalSecret `polyfin-assistant-seed`, lu par la tâche `polyfin-assistant` et, par le store `k8s-polyfin`, par la passerelle MCP | aucune | aucune | non relue | non relue | `polyfin-assistant-seed::seed` — Secret `polyfin-assistant-seed` (namespace `media`) | Manuel : supprimer le Secret ; les liens sont remplacés à la passerelle suivante | `k8s/applications/media/polyfin/assistant.yaml` |
| `polyfin-db-ca` — certificat de l'autorité de la base Polyfin (public), monté par la tâche pour `verify-full` | Paul (kube-ops) | Secret CNPG `polyfin-db-ca` (namespace `media`), monté en lecture seule par les tâches `polyfin-assistant` | aucune | aucune | non relue | non relue | `polyfin-db-ca::ca.crt` — Secret `polyfin-db-ca` (namespace `media`) | Aucun : renouvelé par CNPG | `k8s/applications/media/polyfin/assistant.yaml` |
| `hassio-oidc-client-secret` — secret client OIDC de Home Assistant (Authentik), et le bundle `secrets.yaml` que l'ExternalSecret en dérive | Paul (Authentik et Home Assistant) | Doppler `cluster/prd`, clé `APP_HASSIO_OAUTH_CLIENT_SECRET`, lue par l'ExternalSecret `hassio-secrets` (namespace `home-assistant`), qui écrit le Secret `hassio-secrets` (clé `secrets.yaml`, template) avec les deux entrées OIDC `ha_oidc_client_id` et `ha_oidc_client_secret` | aucune | aucune | non relue | non relue | `hassio-secrets::secrets.yaml` (bundle), `hassio-secrets::ha_oidc_client_id` et `hassio-secrets::ha_oidc_client_secret` — Secret `hassio-secrets` (namespace `home-assistant`) | Manuel : rotation coordonnée du client OIDC Authentik et de Home Assistant ; l'entrée `ha_oidc_client_id` est publique et ne se rote pas | `k8s/applications/automation/hassio/external-secret.yaml` |
| `polyfin-oidc-client-secret` — secret client OIDC du fournisseur d'identité Polyfin | Paul (Authentik et Polyfin ; Polyfin est géré par OpenTofu dans homelab-infra) | Doppler `cluster/prd`, clé `APP_POLYFIN_OIDC_CLIENT_SECRET`, lue par l'ExternalSecret `authentik-blueprint-polyfin` (namespace `auth`) ; la même clé est lue par le serveur Polyfin, hors cluster | aucune | aucune | non relue | non relue | `authentik-blueprint-polyfin::POLYFIN_OIDC_CLIENT_SECRET` — Secret `authentik-blueprint-polyfin` (namespace `auth`) | Manuel : rotation coordonnée du client OIDC Authentik et du fournisseur d'identité Polyfin | `k8s/infrastructure/auth/authentik/extra/polyfin-oidc-externalsecret.yaml` ; `k8s/applications/media/polyfin/README.md` |

## Ce que le registre ne porte pas

Aucune valeur de jeton, de secret ou de mot de passe ; aucune valeur
d'identifiant de client, un identifiant public n'étant pas un secret. Les
identifiants CNPG et les clés R2 de la chaîne de sauvegarde ont un autre
propriétaire et un autre cycle de vie (`docs/operations/cnpg-cluster-inventory.md`,
`docs/operations/plt-286-restic-backups.md`). Le contrat exclut nommément :
`APP_HASSIO_OAUTH_CLIENT_ID` (identifiant de client public),
`R2_CNPG_WRITER_ACCESS_KEY_ID`, `R2_CNPG_WRITER_SECRET_ACCESS_KEY`,
`R2_S3_ENDPOINT` (chaîne de sauvegarde), `polyfin-cnpg-r2-credentials`,
`polyfin-db-app` (Secrets CNPG). Toute autre credential du périmètre doit
figurer au registre : une exclusion absente fait échouer le contrat.

## Périmètre de collecte

Le contrat lit les manifestes de ce périmètre et collecte, dans chaque document
retenu, les identifiants de credential que le document déclare : clé Doppler
d'un `remoteRef` ou d'un `dataFrom`, clé d'un Secret (`secretKey`), nom du
Secret cible d'un `ExternalSecret`, nom d'un Secret monté (`secretName`,
`projected`), référencé (`secretKeyRef`, `secretRef`, `envFrom`) ou tiré
(`imagePullSecrets`). Une référence qui porte une clé est collectée avec elle.
Tout identifiant collecté doit figurer au registre, dans une ligne qui le nomme,
sauf exclusion nommée plus haut. Le registre déclare le périmètre que le
contrat compare à celui qu'il explore (une dérive est refusée) :

- `k8s/applications/automation/hassio` : `*`
- `k8s/applications/automation/music-assistant` : `*`
- `k8s/applications/media/polyfin` : `*`
- `k8s/applications/platform/mcp-gateway` : `mcp-gateway-ha*`
- `k8s/infrastructure/auth/authentik/extra` : `authentik-blueprint-polyfin*`

`*` = tous les documents de l'arbre ; sinon, motif sur `metadata.name`.

## Mise à jour

1. Modifier la ligne du registre (jamais de valeur) et, si une échéance change,
   la règle d'alerte qui l'arme. Une entrée nouvelle passe par le même chemin.
2. Rejouer le contrat : `bash tests/harness/maison-token-registry-test.sh`. Il
   refuse une ligne incomplète, une date relue sans sa date de relecture, une
   valeur, une échéance contredite par la règle d'alerte, un identifiant ou une
   clé de Secret absent du registre, un câblage `Secret::clé` ou une clé cités
   que les manifestes ne déclarent pas, un périmètre qui dérive, un runbook qui
   ne renvoie plus vers ce registre, une limite de détection non écrite.
3. Le refus de valeur porte sur les formes qu'un secret prend : clé privée,
   jeton de forge, JWT, hexadécimale longue, UUID, mélange court mixed-case
   avec chiffre, mot de passe usuel ou composé de mots usuels (`password123`),
   long à forte entropie. Une valeur collée hors de ces signatures peut
   passer : le filet réel est `gitleaks`.
4. Une relecture se prouve au runtime, à la source que la colonne « Source de
   la relecture » nomme : l'identité `agent-operator` (`scripts/kubectl-ro.sh`)
   ou le job qui porte le jeton, jamais l'identité opérateur ni une console.
