---
title: SilverBullet (notes)
description: Single Markdown space for people and agents, first setup, backup and rollback
---

# SilverBullet (notes)

SilverBullet serves one Markdown space, `knowledge`, at `https://notes.smadja.dev`. The route is internal only (LAN and
NetBird). People and agents read and write the same files on the `silverbullet-data` volume, without any sync step.

## No code runs from notes

Agents write notes, so nothing in a note can run in a reader's browser.

- nginx adds `disableSpaceLua`, `disablePlugs` and `disableSpaceStyle` to `/.config`.
- `Library/` of the space is a read-only mount. This one is required: a `-- boot: true` block there runs despite
  `disableSpaceLua`.
- nginx refuses HTML and JavaScript files from the space and sandboxes every `/.fs` and `/.revisions` response.
- The server listens on the pod loopback only.

Don't create a second space in the Dashboard: it would not have the read-only mount.

## Network

The pod reaches DNS and the internal Gateway (OIDC) only. `egressDeny` closes the Kubernetes API and the private `10/8`
range,
which the cluster-wide policy would add. DNS stays open to any name.

## Upgrade

`tests/harness/silverbullet-contract-test.sh` fails on a new SilverBullet version. Before you change the qualified
version in the test, prove on an isolated instance with the new version and fictitious notes:

1. A page with a `${...}` expression and a `space-lua` block runs nothing in the browser.
2. `/.config` returns the three `disable*` settings.
3. `server.json` still has `runtimeApi` and `mcp` (the pod doesn't start otherwise).

## First setup (owner, once)

1. Read the generated admin password, from homelab-infra:
   `just kubectl -n silverbullet get secret silverbullet-admin -o jsonpath='{.data.password}'` and decode it with
   `base64 -d`.
2. Sign in as `admin` at `https://notes.smadja.dev/.dashboard`.
3. **Settings → Server**: set the primary URL to `https://notes.smadja.dev`.
4. **Settings → Authentication**: OpenID Connect, issuer `https://auth.smadja.dev/application/o/silverbullet/`, client
   ID `silverbullet`, client secret copied from the Authentik provider. Test, then enable.
5. **Users**: add your SSO account (email) and make it a `write` member of `knowledge`.
6. **Users**: add a local account `agent`, not an administrator, `write` member of `knowledge`, Runtime API off. Its
   password is used only to approve the MCP connection. Agents never receive it.

## Add a person

SilverBullet access doesn't need any Authentik administration role.

**Prerequisite:** a decision in the homelab-infra journal that names the person, merged by the owner.
`D-2026-12-08-07` requires one for each added person; `D-2026-12-08-09` (homelab-infra pull request 951) covers Maureen
only. A member of `knowledge` reads the whole space, notes written by agents included, and a `write` member can change it.

1. In Git, add the person's existing Authentik username to `users` of the group `silverbullet-users`, in
   `k8s/infrastructure/auth/authentik/extra/blueprints/apps-silverbullet.yaml`, by pull request. Don't add the member in
   the Authentik interface: the next blueprint apply removes it. `maureen` is already declared.
2. In the SilverBullet Dashboard, **Users**: add the SSO account (same email), not an administrator.
3. Make the account a `write` or `read` member of `knowledge`.

To remove access, disable the SilverBullet account, then remove the username from `users` by pull request. Keep
`users: []` when no member is left: without the attribute, the apply keeps the current members.

## Agent access

The native MCP endpoint is `/.mcp` (OAuth 2.1, consent per space). The shared agent gateway connects it. An agent can
create and modify pages. It has no delete tool, but it can empty a page.

## Backup and recovery

- Native history: one commit after 30 seconds without a change, 300 seconds at most. Intermediate states are lost.
- Velero schedule `velero-daily-silverbullet`, file-system backup to R2, 14 days.
- Restore drill: `scripts/velero-restore-drill.sh` into an isolated namespace, then compare file hashes. Restore
  `drill-silverbullet-20261208195951` from backup `velero-daily-silverbullet-20261208195558`: `VERIFY=PASS`, same hashes
  for the two pages and the four account and settings files.

## Rollback

Revert the pull request. Argo CD removes the workloads and the route. The namespace and the volume are annotated
`Prune=false,Delete=false`, so the notes stay on the volume.
