# Polyfin live TV — Stremio addon (static)

Six free-to-air channels (France 24 FR/EN, Euronews FR/EN, Africanews FR/EN; Arte and KTO removed 2026-12-31: HTTP 500/404 and no compatible stream), French and English only. Type `tv`, one catalog `chaines`, served as static files by `raw.githubusercontent.com` (already allowed in Polyfin's egress). No pod, no new route, no new public exposure.

- Layout: `static/manifest.json`, `static/catalog/tv/chaines.json`, `static/meta/tv/<id>.json`, `static/stream/tv/<id>.json`. IDs use the prefix `smadjatv-`.
- Streams point **directly** to the broadcasters' own CDN HLS addresses (no token, no account). Source of the addresses: iptv-org `fr.m3u`; publication by each broadcaster is NOT_PROVEN.
- No programme guide: no verified source. A date-aware catalog (native EPG) can be added later.
- Registration and egress notes: `k8s/applications/media/polyfin/README.md`, section Live TV.
- Runtime behaviour in Polyfin 0.174 (static Stremio paths, stream playback) is NOT_PROVEN until tested after merge.
- Test: `node --test integrations/polyfin-radio-eclipse/static.test.mjs (the TV checks live in that file, already played in CI)`.
