# Vikunja 2.8.0 native MCP

## Veille levée le 30/12/2026 (PLT-1110)

L'application tourne de nouveau (un réplica, base sortie d'hibernation, sauvegarde hebdomadaire reprise) pour l'essai du module Tâches. Historique de la veille : application à zéro réplique, base en hibernation CNPG, `ScheduledBackup` suspendue. Volumes, secrets, routes,
objets Authentik et sauvegardes existantes sont conservés. Aucun nouveau point de sauvegarde des données
pendant la veille : le Schedule Velero `velero-daily-vikunja` ne sauvegarde que les objets (aucun volume monté,
rétention 14 jours), la sauvegarde récurrente Longhorn ne traite pas un volume détaché.

Reprise : un revert de la PR de mise en veille, puis vérifier que l'annotation `cnpg.io/hibernation` a disparu
ou vaut `"off"` sur le Cluster.

The deployment in `deployment.yaml` pins Vikunja `2.8.0`. Upstream provides a
native Streamable HTTP MCP endpoint at `/api/v2/mcp`; this lane adds no wrapper,
broker, client configuration, token, or runtime route.

## Proposed task tools

The synthetic contract at
[`tests/fixtures/vikunja-mcp-task-tools.json`](../../../../tests/fixtures/vikunja-mcp-task-tools.json)
uses only `https://vikunja.invalid/api/v2/mcp`. It describes a future bearer
token with `mcp:access`, `tasks:read_all`, `tasks:read_one`, `tasks:create`, and
`tasks:update`, and proposes `tasks_list`, `tasks_read`, `tasks_create`, and
`tasks_update` for a personal task workflow.

Vikunja 2.8.0 exposes a much larger MCP operation catalog. The upstream tool
exposure allow-list and API-token route permissions are separate controls; the
fixture's tool list does not prove that the server refuses other operations.
The upstream token permission `tasks:update` is route-wide and cannot limit
updates to due date, priority, or completion fields. `tasks:delete` and
sharing/team administration are not part of the proposed token permissions.

## BOT_SECRET_CONTRACT (R2, inactive)

The following is the existing declared target for a future bot credential. It
does not create or authorize the bot, project grant, Secret, ExternalSecret,
client or runtime connection:

- Owner/project: Paul Personal; access only to that project with project rights
  `1` (read/write), never admin rights.
- Bot username: `bot-talos-vikunja-bot`.
- Doppler key reference: `APP_VIKUNJA_BOT_TALOS_TOKEN` (name only; no value in
  Git, fixtures or logs).
- Future ESO target: `vikunja-mcp-bot`, key `VIKUNJA_MCP_TOKEN`.
- Token permissions remain `mcp:access`, `tasks:read_all`, `tasks:read_one`,
  `tasks:create`, and `tasks:update`; they do not grant deletion or project/team
  administration. `tasks:update` is route-wide, as described above.
- Expiry, rotation and the consuming MCP client must be explicitly chosen
  before a token or secret is created.

Bot creation, project sharing, token creation and Secret delivery remain
reserved to the later R2 action in PLT-362; this fixture change does none of
them.

## Evidence and activation gate

`deployment.yaml` is static evidence of the image version only. The actual
endpoint availability, bearer identity, project membership, effective route
permissions, tool filtering, refusal, revocation, audit attribution, isolation,
and data sent to a model are **NOT_PROVEN**. SSO alone is not backend
authorization evidence.

Activation waits for PLT-769 and the shared PLT-796 recipe. Creating the bot,
granting its project access, and minting/delivering a token are reserved actions
tracked in PLT-362. No real bot, token, client, or service call was made for
this fixture tranche.

## Canonical sources

- [Vikunja MCP guide](https://vikunja.io/help/mcp/)
- [Vikunja API v2 guide](https://vikunja.io/docs/api-v2/)
- [v2.8.0 MCP exposure allow-list](https://github.com/go-vikunja/vikunja/blob/v2.8.0/pkg/modules/mcp/exposure.go)
- [v2.8.0 MCP connection settings](https://github.com/go-vikunja/vikunja/blob/v2.8.0/pkg/routes/api/v2/mcp.go)
