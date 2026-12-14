# Invoice Ninja — Studio Lechaplais

**Retiré le 08/12/2026 (PLT-737)** : zéro réplique, CronJobs suspendus, route supprimée. Volumes, secrets et sauvegardes conservés. Retour arrière : revert de la PR. Sauvegarde finale : Velero `invoice-ninja-final-20261208` (expire le 08/12/2027). La suppression des données attend un mandat du propriétaire. Le planning quotidien et Longhorn ne sauvegardent plus les volumes (aucun pod, volumes détachés) : après 14 jours, il reste les PVC, la sauvegarde finale et les sauvegardes Longhorn déjà faites.

Pinned upstream: Invoice Ninja 5.13.43 Debian image (immutable OCI digest),
MySQL 8.4, Redis and the upstream nginx-unprivileged runtime pattern.

Invoice Ninja ships an official Helm chart, but its current chart still tracks
an older application line and does not expose the repository's generic OIDC,
ESO and Gateway API contracts cleanly. This Kustomize wrapper therefore stays
thin and uses the current upstream Debian runtime directly. Re-evaluate the
chart when those gaps are upstream.

Authority:
- Invoice Ninja: clients, quotes, projects/timesheets, invoices and portal.
- D1: e-shop orders, immutable license agreements and entitlements.
- Stripe: payment.
- SuperPDP: French PA/e-invoice/e-reporting transport.
- PostHog: analytics/marketing/automated messages.
- Migadu: human mailbox and low-volume Invoice Ninja SMTP, currently deferred.
- Internal MCP: the pinned MIT `DSS-AI/invoice-ninja-mcp` manifests are **dormant**.
  The previous OpenClaw/Paperclip consumers are retired. Their bearer-token
  references and ingress authorization are removed from the active graph.
  The original upstream server **refuses startup** unless at least one
  `MCP_TOKEN_*` is configured, so removing the tokens without deactivating its
  Deployment would leave Invoice Ninja Degraded. Reactivate only with a
  reviewed OpenConnector consumer identity, scoped bearer token and Cilium
  ingress. Keep the Invoice Ninja API token separate from MCP client auth.
  No business database, volume, main application or backup is removed.

The public Stripe webhook commits to D1 before any projection here. Never make
checkout availability depend on this namespace.

The dormant MCP has no public HTTPRoute. Its stored example configuration
keeps invoice creation/status/send/cancel capabilities disabled. These defaults
must remain when a future agent-specific MCP is qualified.


The upstream Debian image performs root-owned first-boot filesystem preparation;
the namespace therefore uses Pod Security Baseline rather than a custom image.

A daily `mysqldump --single-transaction --set-gtid-purged=OFF` runs at 04:15 UTC
into the existing `invoice-ninja-storage` PVC. `--set-gtid-purged=OFF` is
required: with its default (`AUTO`), mysqldump locks the tables with a
`FLUSH TABLES WITH READ LOCK` that asks for a global `RELOAD` or `FLUSH_TABLES`
right, which the `ninja` backup account does not hold (`GRANT ALL ON ninja.*`
only) — the Job failed with `Access denied ... (1227)` (PLT-668). The dump keeps
`--single-transaction`, so it stays a consistent snapshot, and no longer
carries `SET @@GLOBAL.GTID_PURGED`, which a restore into an empty instance does
not need. Velero runs at 04:35 UTC and therefore captures both
the application storage and the latest logical SQL dump without introducing a
second backup destination or long-lived backup credential.

Before real customer data, run the isolated restore drill in
[`RESTORE.md`](RESTORE.md). It proves both paths: restore the namespace/PVCs
with Velero, then validate that `logical-backups/mysql-latest.sql` can rebuild
the Invoice Ninja database into an empty MySQL instance.


## Mail bootstrap

Invoice Ninja intentionally starts with `MAIL_MAILER=log`. The Migadu domain is
not currently visible through the Migadu API, so SMTP is not a deployment
prerequisite and `APP_INVOICE_NINJA_MAIL_PASSWORD` is not part of the runtime
ExternalSecret.

When `lechaplais.com` becomes API-visible and the Terraform mailbox root has
applied successfully, enable SMTP in a separate reviewed PR. Do not make
Invoice Ninja availability depend on that external bootstrap.
