# Polyfin — family media pilot (public via Cloudflare Tunnel, application auth)

Status: **OFFICIAL 0.117.2 PILOT / PUBLIC ON `tv.smadja.dev` VIA TUNNEL**.
Owner decision (chat, 2026-12-06): « pour tv.smadja.dev ça doit être publique
via tunnel ». `tv-http-route.yaml` (object `aiostreams-family`, owned by
Polyfin since PLT-392, backend `polyfin:80`) attaches to the `external` and
`internal` Gateways; the Cloudflare Tunnel wildcard `*.smadja.dev` reaches the
`external` Gateway. There is **no Cloudflare Access** in front of
`tv.smadja.dev`: protection is Polyfin's own authentication only (native
accounts, Quick Connect, Authentik OIDC with `create_accounts = false`).
`media.smadja.dev` (`polyfin-media-route.yaml`) stays internal. No other host,
route kind, Ingress or LoadBalancer/NodePort Service is admitted; the contract
test pins the exact `name|hosts|namespace/parent[#sectionName]|backends` list
and refuses any `RequestMirror` filter.

Runtime probe (2026-12-06, through a Cloudflare edge, anonymous): `/web/` and
`/admin/` return 200 (the single-page application shell, no data);
`/Users`, `/Items`, `/System/Info` and `/admin/api/users` return 401;
`/System/Info/Public` (server name, version) and `/QuickConnect/Enabled`
answer anonymously; `/Users/Public` returns an empty list. NOT_PROVEN: that
self-service sign-up is impossible, brute-force throttling of native sign-in,
Cloudflare WAF or rate-limit rules for this host.

The existing `polyfin-data` PVC is intentionally 20Gi. Polyfin stores
rebuildable source and artwork caches below `/data/cache`; the former 5Gi
pilot volume reached 100% during normal catalogue use and caused write
failures. The correction expands the existing Longhorn volume in place and
does not remove application data or cache contents.

The T2 admission is machine-checked by
`.github/polyfin/private-pilot-admission.json` (perimeter mode
`public-tunnel-app-auth`) and `scripts/polyfin-admission-check.sh`. It is bound
to the official upstream `ghcr.io/moodiness/polyfin:0.89.2` linux/amd64 digest
and expires at `2026-12-20T23:59:59Z` after ONE owner renewal of 7 days
(2026-12-06, « Polyfin on renouvelle, je suis ta reco »; not renewable, see
`docs/operations/polyfin-public-renewal-2026-12.md`). The original window was 7 days: the
decision date is recorded as a calendar date (`decidedAt: 2026-12-06`, no time
of day, none is invented) and the checker refuses an expiry after decision day
+ `maxDays` (<= 7) at 23:59:59Z, a decision dated after "now", and an expiry
more than `maxDays` days after "now". `approval.expiresAt` is the single
expiry source (`admission.expiresAt` is refused in this mode). Limit:
`decidedBy: owner` and `decidedAt` are only strings written in the JSON; the
checker cannot authenticate them. The real guard is Paul's review and merge of
the change that sets them. The private-pilot acceptance of
2026-11-30 expired on 2026-12-05 and is **not** renewed: the finding
rationales were written for a private perimeter and were not re-triaged for
public exposure (each rationale now says so, and the checker refuses a
rationale or control that still claims the private perimeter), and the image scan was not replayed since 2026-11-30 (run
`46322899587`). Merging the public perimeter is the owner's explicit acceptance
of these residuals, including the CRITICAL libxml2 `CVE-2026-6653`, under
public exposure. Renewal needs a new owner decision and a replayed scan. The upstream release and GHCR digest are recorded, but
no upstream Cosign signature or GitHub artifact attestation was found and none
is claimed. Trivy output remains complete and visible.

The initial local Trivy qualification found **68 HIGH/CRITICAL occurrences
across 29 CVEs**. The latest authoritative CI scan (`42379080630`) found
**73 occurrences across 34 CVEs**: three newly reported affected HIGH
findings (`CVE-2026-115506`, `CVE-2026-119374`, `CVE-2026-119379`) and two
findings marked fixed (`CVE-2026-85091`, `CVE-2026-78661`). The new affected
findings are explicitly recorded as temporary T2 residuals; the fixed ones
are tracked as `mustBeAbsent`. Trivy output remains complete and visible.

### Upgrade 0.61.1 to 0.85.0

Complete Trivy scan of the `linux/amd64` digest (Trivy 0.68.2, Debian 13.7,
`HIGH,CRITICAL`, vulnerabilities only): **70 occurrences**. Five tracked CVEs
are gone (`CVE-2026-111943`, `CVE-2026-78667`, `CVE-2026-78669`,
`CVE-2026-97031` and the zlib `CVE-2026-76844`), and the policy entries were
removed. One CVE is new and unreviewed: **`CVE-2026-124709`** (HIGH,
`libssl3t64` and `openssl-provider-legacy` 3.5.7-1~deb13u2, no fix), so
`scripts/polyfin-admission-check.sh` failed against the real scan until the
operator accepted it as a temporary T2 residual (same private perimeter and
the same 2026-12-05 expiry); the check now passes on the real scan. The `linux/arm64` image (the A1 cluster
architecture) reports a subset of the same CVE ids.

Behaviour changes to decide or perform at the operator console (none of them
is in Git; the Polyfin provider root is dormant):

- **Server addon streams go through Polyfin for members** (0.83.0). The
  setting **Send apps to the source** (Settings > Playback, off by default)
  sends apps back to the source, but then shows the source address, its keys
  and IPTV credentials to the users who play. Keeping it off creates a media
  relay path through the server, which conflicts with the direct-TorBox rule;
  turning it on is only acceptable if every user may know the AIOStreams
  manifest URL. Decide before opening the route to members.
- List the Gateway under **Settings > Security > Known proxies**, or users
  restricted to the local network cannot sign in or play through it.
- The AIOStreams source is added by its in-cluster address, which counts as
  local: a source added by a public address no longer reaches local addresses.
  If AIOStreams answers redirect to a public host, add that host separately.
- Subtitle files and playback addresses are bound to a user and device;
  scripts must use the `DeliveryUrl` from PlaybackInfo.
- `POLYFIN_SECRET_KEY` now derives the signing secret: everything signed
  before stops working once at first start. Keep the key with the backups.
- 24 database migrations (0233 to 0257) run at first start; take a backup
  first. The connection pool is capped at 10.
- The security release 0.83.0 fixes twelve medium advisories that 0.61.1
  still has, among them subtitle files served without credentials and a
  member reading source addresses with addon keys.

Suggested operator settings from the research pass (unverified on this
server): order versions by **Preferred audio language** first, keep **Sync
addon subtitles** on and keep playback without conversion preferred. No
release up to 0.85.0 adds a subtitle-language allow-list.

The previous downstream build/backport evidence is historical only. It is
preserved in closed PR [#1018](https://github.com/SmadjaPaul/kube-ops/pull/1018)
and is not part of the official-image promotion path.

### Upgrade 0.85.0 to 0.89.2 (proposed, not admitted)

Reason: 0.89.2 reports tracks as downloadable (moodiness/polyfin#1504); Music
Assistant needs it (PRD-97). Images: `linux/amd64`
`sha256:f90a48136d8b67f04b4187d6ff3f23d0b901ac40bc4b28240d80722356956f08`,
index `sha256:3f00dbfae7d33cb04ff76656dc85d3ebe8f271161e4ce0d6cfb7654cef6899f0`
(release commit `6924a46d9c7f2237b6bd5ef65adcb3034b5e6bc3`). The T2 admission
still names 0.85.0: the operator must review the complete scan of this digest
and rebind `.github/polyfin/private-pilot-admission.json` before any merge.

- 18 database migrations (0267 to 0284) run at first start.
- 0.86.0 stores addon and IPTV addresses encrypted with
  `POLYFIN_SECRET_KEY`; "Prefer versions the app plays without conversion"
  turns on.
- 0.87.0 replaces `sendAppsToSource` with `sendToSource` in the admin API and
  turns "Start remote plays faster" on. `terraform-provider-polyfin` still
  reads `sendAppsToSource` (`homelab-infra` `terraform/polyfin`): its plan is
  expected to fail until the provider follows.
- 0.88.0 turns the Live TV pause buffer on (disk use on `polyfin-data`).
- Rollback: reverting the pin does not undo the migrations. Restore the
  pre-bump backup completed at 2026-11-29T23:44:39Z (before 0.89.2) from the R2 object store
  `polyfin-r2-store` into a NEW Cluster (see below).

### Upgrade 0.89.2 to 0.117.2 (proposed 2026-12-14, owner merge required)

Reason: three HIGH upstream advisories published on 2026-12-02 affect 0.89.2
and are fixed in 0.101.0 (GHSA-rjwm-4747-6hf5, sign-in tokens in media
addresses opened the whole API; GHSA-736h-fhv8-p8wv, account linking by name;
GHSA-jr42-6vcg-q5j8, restored backup pictures). Trivy does not report them.

- Database migrations from 0285 run at first start. Reverting the pin does not
  undo them: rollback restores a pre-bump backup into a NEW Cluster.
- Take and verify an on-demand backup of `polyfin-db` before the merge.
- After the upgrade, revoke the API keys made before 0.101.0 and sign devices
  out (advisory GHSA-rjwm-4747-6hf5).
- NOT_TESTED: Apple TV, Android TV, Music Assistant, Authentik OIDC sign-in,
  `terraform-provider-polyfin` plan.

## Historical upstream vulnerability baseline — 2026-10-27

The downstream-candidate material below is historical evidence only. It is not
an approval for the official 0.61.1 image and must not be revived as a build
pipeline.

Exact target:
`ghcr.io/moodiness/polyfin:0.50.0@sha256:b544e75ae8f028214d6dd1ea7fd55094b75211c081a41d7c6afe0917637cc719`
on `linux/amd64`; Trivy **v0.76.1**, Debian **13.7**, OS + library,
`HIGH,CRITICAL`, `ignore-unfixed=false`. CI keeps an immutable workflow
artifact for 14 days and **fails deliberately** when severe findings exist.
The scanner and date matter; reruns against newer advisories may differ.

| Group | Occurrences | Unique CVEs | Fixable unique CVEs |
| --- | ---: | ---: | ---: |
| Debian OS packages | 57 | 19 | 2 |
| Go standard library in Polyfin binary | 4 | 4 | 4 |
| **Total** | **61** | **23** | **6** |

**First upstream patch candidate (not a signed or validated image):**
- Rebuild Polyfin using patched Go **1.27.3** instead of upstream
  `golang:1.27.1-alpine`: four vulnerabilities in `stdlib`
  (`CVE-2026-111943`, `CVE-2026-78667`, `CVE-2026-78669`,
  `CVE-2026-97031`). Pin the updated Go base image by digest.
- Apply current Debian Trixie security updates in the *final runtime
  stage* (not merely the build stage): fixes published for
  `CVE-2026-103111` (`libpcre2-8-0`) and
  `CVE-2026-84782` (`libssl3t64`, `openssl-provider-legacy`).
- After patching: rebuild/publish with signed provenance, SBOM and
  verified OCI digest; rescan the exact `linux/amd64` candidate.
  Never assert that rebuilding from the same source automatically fixes
  unfixed Debian packages or authenticates the publisher.

The downstream v0.50.0 builder (Dockerfile patch and manual build workflow)
was removed: the deployment uses the official upstream image, pinned by digest.

## Approved downstream candidate

The approved private-pilot image is:

`ghcr.io/smadjapaul/polyfin-downstream:0.50.0-patched-01dfcfa30e78-run40564826453-attempt1@sha256:0b05483c047bb904dfcb8c4e893c528223833c7903ae8f193b4f31475ad5eaf3`

Its exact `linux/amd64` Trivy result is 54 HIGH/CRITICAL occurrences across
17 residual CVEs after the six correctable CVEs were eliminated. The full
candidate evidence is the GitHub Actions artifact
`polyfin-downstream-candidate-01dfcfa30e78aaf6f28115180d8c90fb61cfc334` from
workflow run 40564826453. Cosign identity, GitHub SLSA provenance and the
SPDX SBOM are recorded in the PR evidence. The admission policy does not
hide these findings; it only authorizes this exact digest until its expiry.

**Other findings:** 17 remaining unique Debian CVEs have no fixed-version
entry in the scanner, including Trivy **CRITICAL `CVE-2026-6653`**
(`libxml2`, a malformed-XML denial-of-service scenario). Debian's
Trixie tracker describes it as `no-dsa` / minor; that is *not* a
proof of non-reachability in Polyfin, especially with XMLTV, image
processing, subtitles and FFmpeg/Tesseract dependencies. Need concrete
runtime linkage and reachable-input analysis before considering any
limited internal-pilot risk acceptance. Never bypass Trivy silently,
suppress whole package families, or relax all media/network gates.

### Residual CVE reachability assessment

This is a reachability review, not a waiver. The official upstream image was
built for `linux/amd64`; `/polyfin` is a static Go binary, while FFmpeg and
Tesseract are separate child processes. The container runs as UID 65532 with a
readonly root filesystem and no extra capabilities.

| CVE group | Component(s) | Evidence from the image/application | Disposition |
| --- | --- | --- | --- |
| `CVE-2025-69720` | ncurses / `libtinfo6` | `infocmp` is present but Polyfin does not invoke it; network input cannot reach that CLI directly. | Residual, no waiver |
| `CVE-2026-16742` | systemd / `libsystemd0`, `libudev1` | No systemd init or `systemd-homed` service is started; Polyfin is nonroot. | Residual, no waiver |
| `CVE-2026-54369` | `libacl1` | Loaded transitively by the optional Tesseract toolchain; no evidence that Polyfin reaches the vulnerable ACL pathname APIs. | Residual, runtime/vendor proof required |
| `CVE-2026-6653`, `74860`, `86138`, `86139`, `86140`, `86142`, `86143`, `86144` | `libxml2` | Tesseract's native dependency tree loads `libxml2`; Polyfin's own XML decoding uses Go `encoding/xml`. XMLTV and subtitle inputs are potentially untrusted, but the vulnerable libxml2 call paths were not proven. | **CRITICAL/HIGH residual, blocks admission** |
| `CVE-2026-76642`, `78408`, `78409`, `78410` | util-linux | `mount`/`nsenter` are present as base-image helpers but are not invoked by Polyfin; UID 65532 has no mount capability. | Residual, no waiver |
| `CVE-2026-88806` | libX11 | Present through optional graphics dependencies; no X server is configured and baseline FFmpeg linkage does not load it. | Residual, optional GPU path proof required |
| `CVE-2026-9538` | `perl-base` | Perl is present in the base image but is not an application entrypoint or child process. | Residual, no waiver |

Debian records several of these as Trixie `no-dsa`/minor while fixing them in
unstable, including [ncurses](https://security-tracker.debian.org/tracker/CVE-2025-69720),
[util-linux](https://security-tracker.debian.org/tracker/CVE-2026-76642) and
[libxml2](https://security-tracker.debian.org/tracker/CVE-2026-6653). That is a
vendor prioritization, not evidence that the vulnerable code is unreachable in
this application. No temporary exception is applied automatically.

**Remaining gates:** verified official release and immutable GHCR digest;
no upstream Cosign signature is claimed because none was found;
specific CVE remediation + justified treatment of any remaining
findings; user authorizes any documented temporary risk acceptance;
successful backup restore; actual runtime device/direct-play tests.
Public route and Polyfin admission remain OFF.

## Historical security evidence for v0.50.0

- Preserve the **exact Trivy JSON** from the pinned OCI index and the
  `linux/amd64` workload image; list all HIGH/CRITICAL IDs, component, installed
  and fixed version, Debian/Go/FFmpeg origin, exploitability and reachability.
  A count of 6 HIGH alone is not enough to choose a safe remediation.
- Upstream `v0.50.0` uses `docker/build-push-action` with
  `provenance: mode=max` and `sbom: true` in
  `.github/workflows/ci.yml`, but has no Cosign signing step there.
  BuildKit **unsigned** provenance and SBOM are useful to audit but are not
  equivalent to a verified publisher signature. Confirm the OCI attestations
  refer to the pinned digest and repository/commit; never claim Cosign PASS.
- Prefer an upstream patched and signed release. If unavailable, consider a
  separately reviewed, **reproducible minimal downstream image rebuild** from
  the exact tagged source with patched dependencies, Trivy/SBOM/provenance,
  user-controlled signing and a pinned immutable digest. It is an explicit
  maintenance trade-off, NOT permission to turn off the admission gate.
- This draft's CI does not run the security gate or prove runtime. Keep Argo
  Polyfin admission OFF until the candidate image passes the approved policy.
- `polyfin-db` now declares `spec.plugins` with `isWALArchiver: true`, bound to
  `polyfin-r2-store` (Cloudflare R2). Verify that the Barman CNPG-I operator exists in the
  cluster and inspect WAL archival status, a successful backup AND a restore
  before reporting backup operational.
- The configured AIOStreams HTTPS manifest uses split DNS / internal Gateway
  `10.0.20.192:443`; direct Pod-to-Pod access to `aiostreams:3000`
  is not allowed by AIOStreams ingress. Test Cilium VIP hairpin at runtime.

This is the upstream [Polyfin](https://github.com/moodiness/polyfin) Jellyfin
API server. Existing AIOStreams (TorBox, Comet, Meteor, AIOMetadata, Cinemeta)
and Jellyfin (local music) stay running unchanged. Polyfin adds individual
viewer accounts, invitations, playlists/history, Live TV and Eclipse sources.

## AIOStreams endpoint: scoped DNS correction (27 October 2026)

The existing Polyfin egress policy permits exactly `10.0.20.192:443`
for HTTPS access to the AIOStreams manifest. The configured manifest uses
`https://aiostreams.smadja.dev/…/manifest.json`, but public Cloudflare
AAAA DNS answers can cause a Pod to select an unreachable external IPv6
address instead of the internal Cilium Gateway.

The Deployment now sets a **Pod-scoped Kubernetes `hostAliases` entry**:
`aiostreams.smadja.dev → 10.0.20.192`. This does not affect other Pods
or public DNS; TLS continues to validate the original hostname/SNI.
No new egress or public route is added. The trade-off is an explicit
coupling to the cluster's internal Gateway VIP: keep this entry synchronized
if the VIP changes, and prefer a proven centralized split-DNS design if the
same issue arises repeatedly across workloads.

**Runtime acceptance (NOT EXECUTED by this GitOps patch):**
1. Confirm the internal AIOStreams HTTPRoute is `Accepted=True` and
   presents the expected TLS certificate on `10.0.20.192:443`.
2. After reconciliation, verify Polyfin Pod `/etc/hosts` maps the exact
   hostname to the Gateway VIP; don't print the configured manifest path.
3. Fetch the **already-configured** AIOStreams manifest from inside the
   Polyfin network namespace with the existing confidential URL. Assert
   HTTP 200, `Content-Type: application/json`, and JSON manifest fields
   `id/name/version/resources`, without exposing its UUID/token.
4. Confirm Hubble shows allowed traffic only to `10.0.20.192:443` and
   no Cloudflare IPv6. Ensure the AIOStreams Pod sees the normal Gateway
   ingress, without expanding ingress rules.
5. Reuse the server-wide AIOStreams source in Polyfin; test one public
   metadata catalog and a title's stream descriptors. Direct CDN playback
   still requires separate client-side evidence, not a server-side relay.
6. If Cloudflare still appears, inspect the exact resolver and HTTP client
   behavior rather than adding `world:443`. Restore the previous
   Deployment if this workaround fails.
7. AIOMetadata `invalid_manifest` is a distinct case: inspect the
   **sanitized response** of its real `/manifest.json` for required
   fields. Never invent an API URL, replace the upstream addon with a
   fake manifest, or leak query/path authentication data.

## Intended topology

- `tv.smadja.dev` is served by `tv-http-route.yaml` (Polyfin, backend `polyfin:80`);
  `media.smadja.dev` by `polyfin-media-route.yaml`.
- App: one Pod (nonroot UID 65532, readonly rootfs), `/data` on Longhorn.
- Database: separate single-instance CNPG `polyfin-db`, with app credentials
  auto-generated in Secret `polyfin-db-app` (field `uri`).
- At-rest application secret: `POLYFIN_SECRET_KEY` from Doppler via ESO,
  key `APP_POLYFIN_SECRET_KEY`. Generate random 32 bytes and store base64,
  retain for backups; never print it.
- `/healthz` = process live; `/readyz` = PostgreSQL ready.
- Cilium egress: identity rules in `networkpolicy.yaml`, plus a public IPv4
  TCP/443 rule (RFC1918, CGNAT and reserved ranges excluded) added by the
  `kustomization.yaml` overlay since PLT-394. The rendered egress is therefore
  not an allowlist. The **global broad media policy explicitly
  excludes Polyfin** because Cilium allow rules are additive.

### Direct-stream boundary and Cloudflare

Polyfin can issue HTTP 302 redirects so supported clients read TorBox CDN
directly; *it can also relay, remux and transcode* when a client cannot use
the original URL. Some IPTV HLS (especially in browsers) is relayed, and
recording intentionally moves bytes through the server. Therefore:
- Test 302/Range/network bytes on Apple TV, iOS, Android TV and browser,
  not only that the stream plays.
- The initial Cilium policy **does not permit CDN or arbitrary IPTV/media
  hosts**. This is intentional staging, not fully functional playback.
  Qualify any egress change from real Hubble observations; never grant world:443.
- Only enable IPTV within LAN/VPN. `tv.smadja.dev` is now public (2026-12-06), so IPTV stays disabled: if a public `tv.smadja.dev` endpoint is
  later created, a public user cannot merely be shown a hidden TV tab:
  Jellyfin API + playback paths need enforceable access isolation. Do not
  publish until remote IPTV *cannot* use the server as video relay.
- No P2P torrenting, WireGuard, inbound UDP discovery or DLNA in this pilot.

## Authentik OIDC status

Polyfin has a native OpenID Connect identity provider (Settings > Security >
Identity provider; upstream issue #217 closed, `docs/sign-in-and-security.md`).
The Authentik side is declared here and in the blueprint
`k8s/infrastructure/auth/authentik/extra/blueprints/apps-polyfin.yaml`
(client `polyfin`, groups `family`, `friends`, `authentik-admins`, plus
`maison-musique` from `identity-maison.yaml`). Authentik reads the client
secret from the Doppler key `APP_POLYFIN_OIDC_CLIENT_SECRET` through
`k8s/infrastructure/auth/authentik/extra/polyfin-oidc-externalsecret.yaml`; the
Polyfin side must read the same key (see below). The Cilium egress to `auth.smadja.dev` is in
`networkpolicy.yaml`.

The Polyfin side is not a Kubernetes manifest: it is a server setting, owned by
OpenTofu as the resource `polyfin_identity_provider` of
`terraform-provider-polyfin` (root `terraform/polyfin` of homelab-infra,
applied by ARC only). Values: issuer
`https://auth.smadja.dev/application/o/polyfin/`, user claim
`preferred_username`, administrator claim `groups` = `authentik-admins`, redirect URI
`https://tv.smadja.dev/admin/api/provider/callback`. The secret is write-only
and never enters the state or Git.

Status (PRD-86, 2026-11-24): applied (provider v0.1.8, homelab-infra#784, ARC
apply). `create_accounts = false`: the first sign-in never creates a Polyfin
account. An administrator creates the account first (it may be "Identity
provider only", without a password) and turns on "Link at the next provider
sign-in"; the next Authentik sign-in under the same name links it.

End-to-end proof (RUNTIME, 2026-11-24), with throwaway users deleted afterwards
on both sides:

- `agent-e2e-20261124` (Authentik groups `test-users` + `family`), Polyfin
  account pre-created and linkable: `/admin/api/provider/start` signs in and
  lands on the Polyfin home of that user; the account becomes "Linked".
- `agent-e2e-out-20261124` (group `test-users` only): Authentik answers
  "Permission denied" on `/application/o/authorize/`; the Polyfin account stays
  unlinked.
- Break-glass: `polyfin-breakglass` stays a local administrator, not linked to
  the provider (so its password sign-in is not replaced); the activity log
  shows its sign-ins after the apply.

Not proven by an agent: the library seen from a Jellyfin client by the test
user (the Quick Connect approval for a test device is left to a human).
Native login and Quick Connect stay unchanged.

Start URL for an SSO sign-in to the admin site: `https://tv.smadja.dev/admin/api/provider/start`.

## Codex activation checklist

1. Inspect current upstream release and published multiarchitecture image.
   **Replace the staging image tag with a verified
   `ghcr.io/moodiness/polyfin:<version>@sha256:<digest>`.**
   Do not enable until pinned. Verify CVEs and upstream release changes.
2. Provision Doppler `APP_POLYFIN_SECRET_KEY` through the normal secure
   workflow, confirm ESO Ready. Do not store values in Git or shell logs.
3. Verify CNPG storage, bootstrap Secret field `uri`, backups to R2
   (`polyfin-r2-store`) and test a restore. Check CIDR/pod labels, supported PostgreSQL version
   and pinned image policy before admitting the root.
4. Confirm `kustomize build k8s/applications/media/polyfin` and repository
   `just check`. Add `- polyfin` to the parent Kustomization in a separate
   reviewed activation PR. No manual kubectl apply or imperative resources.
5. Verify Argo `app-polyfin` Synced/Healthy, `/healthz`, `/readyz`,
   Endpoints and internal TLS. Set the upstream **Known proxies** option
   using actual Gateway identity, and public address only when validated.
6. Load `/admin/`. Polyfin prints a **one-time setup code** in its own logs;
   create operator credentials interactively. Never invent/share secrets.
7. Create two non-admin **invitation** accounts and test isolation,
   password recovery, session revocation, Quick Connect and device sign-in.

## Suggested content configuration (upstream UI, not custom patches)

Use **Content → Sources → Add a source** and **Content → Libraries**.
The admin centrally manages sources for all users; disable their ability to
add personal providers until needed.

| Domain | Provider / source | Verify |
|---|---|---|
| Film & series | One existing AIOStreams Stremio manifest; keep credentials private | discover, metadata, TorBox 302 + seek |
| Anime | AIOMetadata through AIOStreams (Cinemeta fallback), seasonal catalogs | real JP audio + FR external/embedded subtitles |
| Music | Eclipse addon candidate; Jellyfin local music remains unchanged | play/seek, lyrics, playlists, Apple clients |
| Audiobooks & podcasts | Eclipse source or rights-cleared local source | resume/bookmarks; long-lived URL expiration |
| IPTV | Authorized M3U + XMLTV, or Xtream Codes, optionally HDHomeRun | EPG, categories, catch-up, live latency LAN only |

Prefer a small home set (trending movies, popular shows, anime season,
continue watching), genres through Discover, and no duplicated catalog rows.
AIOStreams requires one configuration, not one per Polyfin user. Source
manifest URLs can include encrypted credentials: never commit/log these.

For IPTV prefer a valid licensed source with an XMLTV guide for the pilot.
Keep **recording OFF** until its traffic and disk retention are separately
qualified. Restrict Live TV by user, but *do not mistake account permissions
for network-local-only enforcement*. Playlist URLs and logins are secrets.

## Backup of the application data (PLT-602)

The PVC `media/polyfin-data` (server configuration, rebuildable caches under
`/data/cache`) is covered by the daily Velero/Kopia file-system backup
`velero-daily-polyfin` to the R2 BackupStorageLocation (TTL 336h). The
file-system backup is driven by the Schedule
(`defaultVolumesToFsBackup: true`): it copies the PVC volume `data` and the
`/tmp` scratch (bounded to 1Gi); the radios ConfigMap volume is never copied.
Since PLT-264, `/data/cache` is the separate PVC `polyfin-cache`, excluded
from Velero and from Longhorn backups. The Longhorn offsite recurring job stays the safety net of the whole
volume; it is not a backup in the sense of the contract. Users, watch state
and settings in the database stay covered by CNPG/Barman (`polyfin-db`,
below).

The decision, the acceptance steps (a `Completed` PodVolumeBackup and an
isolated restore) and the rollback are written in
`docs/operations/polyfin-data-backup-coverage.md`. The restore proof is
pending: this page alone proves nothing at runtime.

## Backup CNPG and pre-bump guard (PLT-394 / PLT-46)

State: `polyfin-db` archives WAL and takes weekly base backups to Cloudflare R2
(`polyfin-r2-store`, `backup-r2.yaml`; `ScheduledBackup polyfin-postgresql-weekly`,
Sunday 06:30 UTC). Read-only check on 2026-11-22: Backup
`polyfin-postgresql-weekly-20261115063000` and `polyfin-r2-initial-20261115`
both `completed`, Cluster `ContinuousArchiving=True`, `LastBackupSucceeded=True`.

Before ANY Polyfin version bump (image tag/digest in `deployment.yaml`, Renovate
included), in this order:

1. Record the current pin for rollback:
   `git show origin/main:k8s/applications/media/polyfin/deployment.yaml | grep 'image: ghcr.io/moodiness/polyfin'`
   (keep the full `tag@sha256:digest`).
2. Check the last backup is `completed` and archiving is healthy:
   `kubectl -n media get backup.postgresql.cnpg.io | grep polyfin` and
   `kubectl -n media get cluster.postgresql.cnpg.io polyfin-db -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}'`
   (`ContinuousArchiving=True`, `LastBackupSucceeded=True`).
3. Take a named on-demand Backup (applied once by a reviewed PR or by a
   maintainer, never kept in the Kustomization), named after the bump:
   ```yaml
   apiVersion: postgresql.cnpg.io/v1
   kind: Backup
   metadata:
     name: polyfin-pre-bump-<YYYYMMDD>-<version>
     namespace: media
   spec:
     cluster: {name: polyfin-db}
     method: plugin
     pluginConfiguration:
       name: barman-cloud.cloudnative-pg.io
       parameters: {barmanObjectName: polyfin-r2-store}
   ```
4. Verify: `kubectl -n media get backup.postgresql.cnpg.io polyfin-pre-bump-... -w`
   until `PHASE=completed` with empty ERROR. Do NOT merge the bump before that.
5. Merge the bump, check Argo `app-polyfin` Synced/Healthy, `/healthz`, `/readyz`.

Rollback: revert the bump PR (restores the previous `tag@sha256:digest`
pin; Argo redeploys it). If the new version migrated the schema and the old image
refuses it, restore the pre-bump backup into a NEW Cluster from the R2 object
store `polyfin-r2-store` (`s3://homelab-backup-cnpg/polyfin`, base backup
completed at 2026-11-29T23:44:39Z, before 0.89.2): `bootstrap.recovery` with
`externalClusters[].plugin` (`barmanObjectName: polyfin-r2-store`, `serverName:
polyfin-db`), never over `polyfin-db` in place, and never delete the PVC or the
Cluster (`Prune=false`).

The one-off pre-bump `Backup` object is not part of this Kustomization
(PRD-141, removed on 2026-12-01). A `Backup` resource only triggers and records
the operation: the archive stays in the object store, and its lifecycle is fixed
by `retentionPolicy: "14d"` on the `ObjectStore` `polyfin-r2-store` (plugin
barman-cloud: <https://cloudnative-pg.io/plugin-barman-cloud/docs/retention/>).
The rollback point is therefore the store and the 2026-11-29T23:44:39Z
timestamp (2026-11-30 00:44 Europe/Paris), not a Kubernetes object. A recovery
target later than the 0.89.2 rollout would include the migrated schema.

## Acceptance matrix / rollback

- API and login: `/web/`, `/admin/`, `/healthz`, `/readyz`.
- Device E2E: Apple TV (Swiftfin / Infuse), iOS, Android TV, browser.
- At least one film, one series, one VOSTFR anime, one IPTV channel,
  one music track and one audiobook if legal test media exists.
- Verify direct video source IP/CDN and server TX/RX. A relay is FAIL for
  public TorBox playback, not a reason to broaden egress automatically.
- Backup restore CNPG + PVC + same encryption key; negative policy tests.
- Document PASS/FAIL/NOT_EXECUTED honestly.
- Rollback removes parent Kustomization entry only after reviewing
  Argo prune effects; PVC and CNPG carry `Prune=false` annotations.
  Never delete AIOStreams/Jellyfin state.

Upstream docs:
[Install](https://github.com/moodiness/polyfin/blob/main/docs/installation.md),
[Proxy](https://github.com/moodiness/polyfin/blob/main/docs/reverse-proxy.md),
[Playback](https://github.com/moodiness/polyfin/blob/main/docs/playback.md),
[IPTV](https://github.com/moodiness/polyfin/blob/main/docs/iptv.md),
[Music/addons](https://github.com/moodiness/polyfin/blob/main/docs/addons-and-libraries.md).


## Historical v0.59.0 upstream migration candidate

The original Authentik bridge PR #797 was closed and not merged. Polyfin
upstream shipped OpenID Connect in v0.55.0, so no downstream auth bridge
should be resurrected. The next candidate is official
`ghcr.io/moodiness/polyfin:0.59.0@sha256:613dbcf3c87f1079f028e1ecce0dd04d3b28f3543187d0c5068d32b22c7c6ad3`,
was pinned in an `optional/polyfin-v059` overlay, since removed. It is
superseded by the official 0.61.1 image and its new digest-specific T2
admission. The old downstream evidence remains historical and is not reused.

`media.smadja.dev` is the future private Polyfin hostname. The former
staged `http-route.yaml` duplicate was removed (PLT-392); `tv.smadja.dev` is
the single `tv-http-route.yaml`.

Promotion prerequisites: sign/verify the exact image and provenance,
Trivy scan linux/amd64 including unfixed findings, review any CVEs without
transferring the 0.50 digest waiver, backup and restore the Polyfin CNPG
database before its 0.59 schema migration, qualify the Authentik OIDC sign-in (PRD-86)
(issuer/sub mapping, provisioning, log out, Quick Connect), validate Jellyfin
web/mobile plus AIOStreams/Eclipse network dependencies, then introduce the
route and image into the admitted root in a dedicated PR. A new image does not
inherit the 2026-12-20 public-tunnel exception.
