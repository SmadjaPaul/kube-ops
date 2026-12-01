# BookOrbit — 2026-11-08 owner-approved admission candidate; runtime NOT proven

**Historical decision hold (2026-10-27, PLT-122), superseded by owner approval on 2026-11-08:** The previous ADMISSION_PAUSED gate was a hold on architecture selection. The owner now chooses BookOrbit 3.6.0 as the only new reader and explicitly retires Decypharr, without introducing any replacement downloader while awaiting official upstream TorBox support. This is a reversible *pause*, not an
authorization to delete the staged manifests or any persistent data.

The maintainer has publicly acknowledged previously creating BookLore
(https://www.reddit.com/r/selfhosted/comments/1w9h1b4/). Its governance history
and upstream support are evaluation risks; allegations about software
quality are not equivalent to a demonstrated vulnerability.

Before resuming admission, compare the former Audiobookshelf +
AudiobookRequest workflow (AudiobookRequest and
Audiobookshelf were retired and would need a *new* deployment) with
Calibre-Web Automated for ebooks, and Kavita/Komga for comics/manga.
Chaptarr is an optional acquisition-manager candidate, *not* a reading UI.
Choose based on actual user workflows, French-language metadata, OIDC,
backups, maintainer continuity and a disposable fixture test. In addition,
BookOrbit upstream explicitly marks network/distributed filesystems unsupported
(https://github.com/bookorbit/bookorbit#unsupported-storage-configurations):
qualify the actual Longhorn mount semantics before asserting compatibility;
do not equate a block-backed PVC with a tested supported local filesystem. No new reader
may be admitted by silently reusing BookOrbit secrets or existing PVCs.

**Gate:** changing the Media root to include `bookorbit` requires an explicit
new architecture decision and a separate reviewed admission PR. Retain all
static safety contracts in the meantime.

Updated staged candidate: **BookOrbit v3.6.0** (published 2026-10-28).
The deployment proposal imports `- bookorbit` in its dedicated draft admission branch; this does not prove that Argo, ESO, CNPG, the worker blueprint or the user's OIDC session is Ready.
A dedicated admission PR, image digest and runtime tests are mandatory.

## Current qualification boundary (2026-10-25)

- **STATIC PASS:** the v3.6.0 image is digest-pinned, the workload is
  non-root, the inactive package renders, and the staged contract passes.
- **RECONCILED/RUNTIME:** not applicable yet. `bookorbit` is not imported by
  the Media root and no BookOrbit Deployment, PVC, CNPG Cluster,
  ExternalSecret, ObjectStore or HTTPRoute is present in the cluster.
- **CNPG baseline:** the cluster currently runs CloudNativePG 1.29.1 and the
  Barman Cloud plugin v0.11.0; BookOrbit PostgreSQL health, extension
  availability and backup status remain unexecuted until admission.
- **PVC backup gate:** `bookorbit-data` needs an explicit Velero/Kopia
  filesystem-backup schedule and a restore probe in the admission change.
  The current media schedules do not provide a BookOrbit-specific selector.
- **Identity gate:** the Barman manifest uses the per-bucket Cloudflare R2
  writer (`R2_CNPG_WRITER_*` and `R2_S3_ENDPOINT` in Doppler, bucket
  `homelab-backup-cnpg`), like Immich and Vikunja (PLT-219/PLT-73). Nothing
  goes to Hetzner. No secret value belongs in this repo.
- **Exposure (PRD-122):** the HTTPRoute serves `book.smadja.dev` on
  `Gateway/internal` and `Gateway/external`. Per D-2026-11-30-03 the tunnel
  exposure does not require Cloudflare Access: the BookOrbit authentication is
  the only control. Access (homelab-infra MANDAT 28) stays permitted and
  optional. Rollback: remove `external` first. The former `bookorbit` host name
  is not served.
- **Path gate:** upstream v3.6 creates `APP_DATA_PATH` and its Book Dock
  directory at startup. The configured `/data/book-dock` path is therefore
  a runtime check, not a reason to mutate the shared media-layout job.

The admission PR must sequence the dedicated backup identity, PVC backup and
restore proof, ESO readiness, CNPG health/extensions, and only then the
Argo import. No Decypharr or torrent client is part of the approved BookOrbit deployment. Wait for official upstream BookOrbit native TorBox support; manual Book Dock imports are allowed.

## Private restore/admission procedure (prepared, not executed)

The following evidence is required before a separate admission PR may import
this directory into the Media root. It is intentionally a runbook contract;
this staged PR performs no Kubernetes mutation and no credentialed probe.

1. **Static:** run `kustomize build k8s/applications/media/bookorbit`, the
   staged contract, and `just check`. Confirm that the Media root
   imports `bookorbit`, the route matches the exposure contract above, and
   `backup.yaml` uses the R2 contract (`R2_CNPG_WRITER_ACCESS_KEY_ID`,
   `R2_CNPG_WRITER_SECRET_ACCESS_KEY`, `R2_S3_ENDPOINT`) with no Hetzner
   identity.
2. **ESO/CNPG readiness:** with the canonical operator access harness, verify
   only metadata/status: `doppler-cluster` Ready, the R2 remote key
   names present, `bookorbit-runtime` and the CNPG credential Secret Ready,
   CNPG healthy, PostgreSQL 18 extensions installed, WAL archiving active,
   ObjectStore healthy, and a completed ScheduledBackup. Never print Secret
   values or substitute another identity as a fallback.
3. **CNPG restore probe:** restore the newest completed BookOrbit Barman
   backup into an isolated, disposable namespace/cluster using the same
   R2 identity and `cnpg` recovery procedure. Verify the cluster is
   Ready, the `bookorbit` database opens, all four required extensions exist,
   and a sentinel row/checksum matches. Record RPO/RTO and delete only the
   disposable restore after evidence capture.
4. **PVC restore probe:** create a disposable Velero/Kopia filesystem backup
   of `bookorbit-data`, restore it to a new claim with a distinct name, and
   verify a sentinel file, UID/GID 2501 ownership, `/appdata` readability,
   and the `/data/book-dock` plus `/data/media/books` path contract. Do not
   delete or reinitialize the production claim.
5. **Private admission:** merge the dedicated BookOrbit admission PR only after
   all preceding gates pass. Keep indexer/source egress and
   automatic searching disabled. The owner has approved this target, but tests
   and runtime evidence must precede promotion.

## Upstream-verified features

- Books / comics / audiobooks in user libraries. Requests is labelled Beta:
  user requests -> human moderation -> enabled permitted source -> download
  client -> Book Dock -> library. There are no bundled indexers/sources.
- Torrent download clients include qBittorrent. BookOrbit 3.2.0 source
  (reconfirmed before 3.5.0 upgrade) sends POST to `/api/v2/auth/login`
  WITHOUT category, then calls other endpoints with a SID cookie. This
  matches the **known Sonarr ↔ Decypharr v2.5 category-auth incompatibility**.
  Do not assume it works solely because qBittorrent `/app/version` is 200.
- BookOrbit demands a path mapping even for shared filesystems.
  Both applications mount `media-share` at `/data`, so choose:
  `/data/decypharr-downloads -> /data/decypharr-downloads`.
- Book Dock staging: `BOOK_DOCK_PATH=/data/book-dock`, library:
  `/data/media/books`. Parent `/data` on same filesystem => hardlinks
  possible, but only a real hardlink test can prove it.
- `BOOK_REQUEST_ENCRYPTION_KEY` is mandatory to store client credentials
  securely; it already has an ESO **key-name** contract, not a proven value.
- SSO Authentik staged blueprint is intentionally not imported. Bootstrap a
  local admin first, configure browser OIDC, verify claims and superuser login,
  and only then consider `DISABLE_LOCAL_AUTH=true`.
- Metadata, book indexer and Prowlarr egress are NOT opened yet. A deliberate
  narrow policy change is required when an authorized source is selected.
- NetworkPolicy adds *only a dormant BookOrbit egress* to Decypharr 8282,
  while the Decypharr ingress policy currently DOES NOT authorize BookOrbit.
  Admit matching ingress only after auth regression tests are green.
- No category changes after import or calls to `setCategory`: v2.5 and
  v2.7 implement it with a null filter, risking mutation of the entire queue.
- Existing SABnzbd, audiobook app, Jellyfin libraries, PVCs and live
  Decypharr state remain unchanged by this staging PR.

## Admission gates

1. Resolve + pin immutable image digest for v3.6.0, check upgrade-specific
   API, health route, extension/Postgres dependencies and supported CPU arch.
2. Verify CNPG 1.29+, PostgreSQL 18 `uuid-ossp`, `pg_trgm`,
   `unaccent`, `vector` and Barman Cloud backup ObjectStore, with
   real restore probe or report it NOT_EXECUTED.
3. Provision/qualify (names only) Doppler `cluster/prd` ESO BookOrbit keys,
   CNPG app secret and ingress/tls; no plaintext secrets.
4. Render inactive Kustomize folder and run offline V1 checks. A separate
   exact-SHA PR imports BookOrbit to Media root, after explicit go gate.
5. Bootstrap local superuser, hardening, Authentik/OIDC browser test with
   user/admin isolation and recovery login before disabling local.
6. **Historical, non-blocking (Decypharr retired, PLT-251):** qualify Decypharr no-category qBittorrent login for a **dedicated
   BookOrbit identity** without bypassing `use_auth=true`. Verify protected
   `/api/v2/torrents/info?category=bookorbit` not just `/app/version`.
   Do not send BookOrbit credentials as argv, logs or PR content.
7. **Historical, non-blocking (Decypharr retired):** Cilium BookOrbit->Decypharr 8282 and explicit Decypharr ingress
   from BookOrbit only; prove allow/deny with runtime tests.
8. **Historical, non-blocking (no downloader):** confirm configured category `bookorbit`, file ownership + identity path
   mapping + hardlink test. Keep automated searching off and queue
   non-destructive until safe, authorized source exists.
9. End-to-end with freely redistributable fixture: request, approve, search
   using authorized indexer/source, TorBox cloud completion, file on shared
   PVC, Book Dock import, metadata and reader. No content speculation.
10. Update Linear with STATIC/RECONCILED/RUNTIME per gate.

## Sources

- https://bookorbit.app/installation/
- https://bookorbit.app/book-requests/
- https://bookorbit.app/oidc
- https://github.com/bookorbit/bookorbit/releases/tag/v3.6.0
- https://github.com/bookorbit/bookorbit/blob/v3.2.0/server/src/modules/book-request/download-clients/adapters/qbittorrent.adapter.ts
- https://github.com/nourez/klusty-krab-home-lab/pull/57
- https://github.com/bookorbit/bookorbit/issues/1805
- https://github.com/sirrobot01/decypharr/blob/v2.5/pkg/server/qbit/http.go


## Upstream v3.6.0 candidate — staged only

The pinned BookOrbit image was updated to `ghcr.io/bookorbit/bookorbit:3.6.0@sha256:bbb5da52e96dbbff1dd36f55454f9845e6cde264b4b3428a3ea783124a4ca62e` (upstream release 2026-10-28).
The Media application root still excludes BookOrbit; the existing pause, separate
CNPG/S3 credentials, Velero/Kopia PVC restore, OIDC and filesystem compatibility
gates remain in force. No migration or live rollout is authorized by this change.

## MyAnonaMouse account guard (PRD-119)

The MAM plugin (`plugins/myanonamouse/index.mjs`) reuses the indexer session; no extra secret.

- Every 6 h and on **Test**, it logs one `[mam.account]` line (points, class, ratio, volumes, unsatisfied count).
- A grab is refused when fewer than two unsatisfied slots remain, or when a non-freeleech release would bring the ratio below 2 (`[mam.guard]`).
- `Top up VIP with bonus points` (off by default) buys VIP for a Power User or VIP holding 5000 points once less than 30 days remain (`[mam.vip]`).
