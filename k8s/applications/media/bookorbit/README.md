# BookOrbit — admitted in desired state; user workflow NOT_PROVEN

## Current qualification boundary (checked against kube-ops `main`)

- **STATIC / desired state:** `k8s/applications/media/kustomization.yaml` includes
  `bookorbit`; `argocd-app.yaml` declares the dedicated `media/bookorbit`
  Application. The workload manifest pins BookOrbit **v3.13.0** to digest
  `sha256:35efa51e56a50dc37df2d864da497395f3900cf8dd747ce8d8dc12e721b3d898`.
  The aggregate Media kustomization is an inventory/equivalence input; Argo
  manages the app through its dedicated descriptor.
- **RECONCILED:** this Git state does not establish that Argo is Synced and
  Healthy at this revision. Record fresh post-merge evidence before reporting
  reconciliation as PASS.
- **RUNTIME / USER:** PRD-122 records Authentik OIDC login on
  `book.smadja.dev` from Paul's phone over 4G as PASS (USER, 2026-12-02).
  A first sign-in with a test account created its account (RUNTIME, 2026-12-26,
  see below). Denial for users without a group and KOReader/OPDS
  credentials remain NOT_TESTED or NOT_PROVEN. This file does not establish
  current CNPG, ESO, backup, or Kindle catalogue/download/sync/offline health.
- **Exposure (PRD-122):** desired state uses `livres.smadja.dev` for `APP_URL` and
  `CLIENT_URL`; `book.smadja.dev` keeps `/api` and `/socket.io` (app, OPDS, KOReader) and redirects the
  pages to `livres.smadja.dev`: BookOrbit admits one web callback only. A PWA installed
  from `book` must be installed again from `livres`. The approved tunnel exposure does not require Cloudflare
  Access (D-2026-11-30-03); BookOrbit authentication is the application
  control. Do not add a firewall rule or change exposure as part of this guide.
- **Safety:** keep automated searching and unapproved source egress disabled;
  do not introduce a downloader, change queue categories, or reuse secrets or
  persistent data for another reader without the required review.

The admission decision and desired-state import were delivered earlier under
PLT-251. The 2026-10/11 candidate and admission checklist below are historical
context, not a pending request to add BookOrbit to the Media root again. This
README is not a runtime report; preserve separate STATIC, RECONCILED, RUNTIME,
and USER evidence.

## Compte créé à la première connexion

Réglage fait dans l'interface de BookOrbit (réglages OIDC), le 26/12/2026 ; il
n'est pas dans Git. La première connexion Authentik d'une personne des groupes
`family`, `friends` ou `authentik-admins` crée son compte, avec la seule
bibliothèque « Classique » et aucun droit d'administration (RUNTIME, compte de
test).

- Valeur d'avant : création automatique désactivée, Paul préparait le compte.
- Retour : désactiver la création automatique dans les mêmes réglages. Les
  comptes déjà créés restent.

## Lire sur une liseuse ou un téléphone

**Parcours non essayé sur un appareil réel.** Étapes tirées de la documentation
et du code de BookOrbit 3.13.0.

### Ce qu'il faut

- Votre propre compte BookOrbit.
- Un appareil relié au réseau de la maison, ou à NetBird.
- Une application de lecture : une application compatible OPDS, ou KOReader.
  Son installation n'est pas décrite ici.
- L'administrateur active pour votre compte « Accès OPDS », ou
  « Synchronisation KOReader », selon la méthode.

### Choisir et télécharger des livres (OPDS)

OPDS est un catalogue : votre application y parcourt et télécharge les livres.

1. Dans BookOrbit, sur le web, ouvrez les paramètres, puis **OPDS**.
2. Ajoutez un compte OPDS. Choisissez un nom (3 caractères ou plus) et un mot de passe d'au moins
   8 caractères. Gardez-les pour vous.
3. Dans votre application de lecture, ajoutez un catalogue OPDS avec cette
   adresse, ce nom et ce mot de passe :

   ```text
   https://book.smadja.dev/api/v1/opds
   ```

### Lire et reprendre où l'on en était (KOReader)

1. Dans BookOrbit, sur le web, ouvrez les paramètres, puis **KOReader**.
2. Créez vos identifiants de synchronisation. Ils sont propres à chaque
   personne.
3. Cliquez sur **Télécharger le plugin**. Le fichier contient déjà l'adresse et
   vos identifiants : ne le partagez pas.
4. Décompressez le fichier. Copiez le dossier `bookorbit.koplugin` dans
   `koreader/plugins/` sur l'appareil.
5. Redémarrez KOReader. Le plugin se configure seul.
6. Pour synchroniser sans y penser, activez **Settings > Sync > Auto-sync**
   dans le plugin. Ne configurez pas en plus le plugin « Progress sync » de
   KOReader.

La synchronisation ne concerne que les livres que BookOrbit connaît déjà.

### Ce qui ne marche pas

La synchronisation « Kobo » de BookOrbit est faite pour les liseuses Kobo. Elle
ne concerne pas la Kindle.

### Sources (version 3.13.0)

- [Plugin KOReader](https://github.com/bookorbit/bookorbit/blob/v3.13.0/koreader-plugin/README.md)
- [Page de réglages OPDS](https://github.com/bookorbit/bookorbit/blob/v3.13.0/client/src/features/settings/OpdsSettings.vue)
- [Contrôle d'accès OPDS](https://github.com/bookorbit/bookorbit/blob/v3.13.0/server/src/modules/opds/opds-auth.guard.ts)
- [Page de réglages KOReader](https://github.com/bookorbit/bookorbit/blob/v3.13.0/client/src/features/settings/KoreaderSettings.vue)

## No backup (PLT-1099)

Paul's decision of 2026-12-26: BookOrbit is never backed up, database included. If a volume is
lost, the accounts, reading progress and library metadata are lost. The backup steps of the
historical procedure below no longer apply.

## Historical private restore/admission procedure (PLT-251)

This checklist records the original admission gates. It is retained for audit
context; it does not assert that every runtime probe passed, and it is not a
new authorization to mutate the cluster or rerun a production migration.

1. **Static:** run `kustomize build k8s/applications/media/bookorbit`, the
   staged contract, and `mise run check`. Confirm that the Media root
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
5. **Historical admission:** the dedicated admission change is already in
   desired state. Any future change to exposure, storage, identity, or source
   egress still needs its own review and the applicable checks. Keep
   automatic searching disabled unless a separate authorized source is
   selected.

## Current network and integration boundary

- BookOrbit supports books, comics, and audiobooks. Its request flow depends on
  a human-approved configured source. This deployment also carries a custom
  MyAnonaMouse plugin; this README does not claim that search or download has
  passed an end-to-end runtime qualification.
- Current network rules are in `networkpolicy.yaml`. HTTPS FQDN egress covers
  TorBox API/CDN, LibriVox/Internet Archive/Gutenberg, metadata hosts, MAM
  hosts, and Authentik. PostgreSQL is a separate endpoint rule on port 5432;
  BookOrbit can also reach the dedicated `qbittorrent-mam` API on port 8080.
  A nearby policy comment says MAM source egress remains denied, which conflicts
  with explicit MAM FQDN entries. Treat MAM qualification as NOT_PROVEN until
  that policy intent and runtime behavior are reconciled. Do not infer Prowlarr
  or any other source access.
- Historical only: BookOrbit 3.2 / Decypharr v2.5 qBittorrent auth behavior
  was investigated before Decypharr was retired. That investigation is not
  evidence about the current 3.13.0 integration or the MAM qBittorrent service.
- Current manifest paths: `BOOK_DOCK_PATH=/data/book-dock`, library browse root
  `/data/media`; library folders are siblings (PRD-124), starting with
  `/data/media/books`. Parent `/data` on same filesystem => hardlinks
  possible, but only a real hardlink test can prove it.
- `BOOK_REQUEST_ENCRYPTION_KEY` is mandatory to store client credentials
  securely; it already has an ESO **key-name** contract, not a proven value.
- The manifest keeps local admin and Authentik OIDC configuration in the
  application. One Authentik login was validated from 4G (USER, 2026-12-02;
  PRD-122); family-group authorization and reader credentials have separate
  evidence requirements.
- Historical only: the Decypharr 8282 egress, its ingress, and its v2.5/v2.7
  `setCategory` behavior refer to the retired Decypharr integration. They do
  not describe the current policy or establish the safety of another client.

## Historical admission gates (PLT-251)

1. The original gate resolved and pinned v3.6.0; current desired state is
   v3.13.0 at the digest above. Check upgrade-specific API, health route,
   extension/Postgres dependencies and supported CPU arch.
2. Verify CNPG 1.29+, PostgreSQL 18 `uuid-ossp`, `pg_trgm`,
   `unaccent`, `vector` and Barman Cloud backup ObjectStore, with
   real restore probe or report it NOT_EXECUTED.
3. Provision/qualify (names only) Doppler `cluster/prd` ESO BookOrbit keys,
   CNPG app secret and ingress/tls; no plaintext secrets.
4. The folder is no longer inactive: BookOrbit is imported and has a dedicated
   Argo Application descriptor. Keep static checks in CI for future changes.
5. The original checklist required a local-admin bootstrap and OIDC
   qualification. PRD-122 now records one successful Authentik login (USER);
   family-group authorization, recovery access, and any local-auth disablement
   remain separate checks and are not inferred here.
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


## Historical v3.6.0 candidate

This staging snapshot predates the PLT-251 admission and is retained for history.
It no longer describes the current imported workload, which is pinned to v3.13.0
above.

## MyAnonaMouse account guard (PRD-119)

The MAM plugin (`plugins/myanonamouse/index.mjs`) reuses the indexer session; no extra secret.

- Every 6 h and on **Test**, it logs one `[mam.account]` line (points, class, ratio, volumes, unsatisfied count).
- A grab is refused when fewer than two unsatisfied slots remain, or when a non-freeleech release would bring the ratio below 2 (`[mam.guard]`).
- `Top up VIP with bonus points` (off by default) buys VIP for a Power User or VIP holding 5000 points once less than 30 days remain (`[mam.vip]`).
