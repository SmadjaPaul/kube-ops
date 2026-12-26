---
title: SilverBullet (notes)
description: Markdown spaces for people and agents, first setup, backup and rollback
---

# SilverBullet (notes)

SilverBullet serves Markdown spaces from the `silverbullet-data` volume. The route is internal only (LAN and NetBird).
People and agents read and write the same files, without any sync step.

| Space (folder) | Address | Members |
| --- | --- | --- |
| Shared, shown as `sweatHome` (`spaces/knowledge`) | `https://notes.smadja.dev` | Owner, Maureen, agent accounts |
| Personal (`spaces/perso`) | `https://notes-perso.smadja.dev` | Owner and the owner's personal agent account only |

Without the `perso` binding, `notes-perso.smadja.dev` serves the shared space, and SSO sign-in is refused there.

## Code in notes

Code in notes (Space Lua) is on: search, queries, templates and widgets work. It runs in the browser of the person who
opens the note, with the rights of that account. Agents also write notes, so use a non-administrator account every day.

- The server runs nothing: no shell, no Runtime API, no proxy. nginx refuses these paths.
- The pod has no route to the internet. You can't install a library from a URL.
- nginx refuses HTML and JavaScript files from the space, except `.plug.js` files in `Library/`, and sandboxes the other
  `/.fs` and `/.revisions` responses. This doesn't limit what Space Lua does.

Each space has its own hostname, at path `/`. The nginx rules apply to every hostname at the root. They don't cover a
space under a path, so don't create one.

## Network

The pod reaches DNS, Authentik and the internal Gateway only. `egressDeny` closes the Kubernetes API and the rest of
the private `10/8` range, which the cluster-wide policy would add. DNS stays open to any name.

## First setup (owner, once)

1. Read the generated admin password, from homelab-infra:
   `just kubectl -n silverbullet get secret silverbullet-admin -o jsonpath='{.data.password}'` and decode it with
   `base64 -d`.
2. Sign in as `admin` at `https://notes.smadja.dev/.dashboard`.
3. **Settings → Server**: set the primary URL to `https://notes.smadja.dev`.
4. **Settings → Authentication**: OpenID Connect, issuer `https://auth.smadja.dev/application/o/silverbullet/`, client
   ID `silverbullet`, client secret copied from the Authentik provider. Test, then enable.
5. **Users**: add your SSO account (email) and make it a `write` member of `sweatHome`.
6. **Users**: add a local account `agent`, not an administrator, `write` member of `sweatHome`, Runtime API off. Its
   password is used only to approve the MCP connection. Agents never receive it.

## Personal space (owner, once)

Do these steps in this order.

1. Merge the `kube-ops` change and wait for the sync. `externaldns-private` then publishes the `A` record of
   `notes-perso.smadja.dev`.
2. In the Dashboard, as administrator, **Settings → Server**: set the primary URL to `https://notes.smadja.dev`. Don't
   change the Authentik redirect URI.
3. **New space**, **Blank space**. Name `perso`. **Hostname**: **New hostname**, `notes-perso.smadja.dev`. **Path**: `/`.
   **Folder**: `spaces/perso`. **Who has access**: **Public (not signed in)** is **No access**. Make the owner's account
   and the owner's personal agent account `write` members, Runtime API off. Add no other account.
4. Apply the homelab-infra change that delegates the name to the exact-name resolver.

In the current version, every space signs in through the primary URL, then returns to its own hostname.

## Add a person

SilverBullet access doesn't need any Authentik administration role.

**Prerequisite:** a decision in the homelab-infra journal that names the person, merged by the owner.
`D-2026-12-08-07` requires one for each added person; `D-2026-12-08-09` (homelab-infra pull request 951) covers Maureen
only. A member of `sweatHome` reads the whole space, notes written by agents included, and a `write` member can change it.

1. In Git, add the person's existing Authentik username to `users` of the group `silverbullet-users`, in
   `k8s/infrastructure/auth/authentik/extra/blueprints/apps-silverbullet.yaml`, by pull request. Don't add the member in
   the Authentik interface: the next blueprint apply removes it. `maureen` is already declared.
2. In the SilverBullet Dashboard, **Users**: add the SSO account (same email), not an administrator.
3. Make the account a `write` or `read` member of `sweatHome`. Never add another person to `perso`.

To remove access, disable the SilverBullet account, then remove the username from `users` by pull request. Keep
`users: []` when no member is left: without the attribute, the apply keeps the current members.

## Agent access

The native MCP endpoint is `/.mcp` (OAuth 2.1, consent per space). The shared agent gateway connects it. An agent can
create and modify pages. It has no delete tool, but it can empty a page.

The gateway also gives the personal agent three tools on the HTTP file API for each space: create, read and list, in the
folder `Agent/` only, without replace or delete. `notes_` is the shared space, `notesperso_` the personal space; the
gateway sets the host name of each. See `docs/operations/rakazo-plt-985.md`, « Notes SilverBullet ».

## Backup and recovery

- Native history: one commit after 30 seconds without a change, 300 seconds at most. Intermediate states are lost.
- Velero schedule `velero-daily-silverbullet`, file-system backup to R2, 14 days.
- Restore drill: `scripts/velero-restore-drill.sh` into an isolated namespace, then compare file hashes. Restore
  `drill-silverbullet-20261208195951` from backup `velero-daily-silverbullet-20261208195558`: `VERIFY=PASS`, same hashes
  for the two pages and the four account and settings files.

## Rollback

Revert the pull request. Argo CD removes the workloads and the route. The namespace and the volume are annotated
`Prune=false,Delete=false`, so the notes stay on the volume.
