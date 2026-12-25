# Music Assistant (namespace `music-assistant`)

Music Assistant (MA 2.11.1, version épinglée dans ce dépôt ; déploiement runtime à établir après le merge, voir le runbook) joue la médiathèque Polyfin sur les enceintes Sonos, pilotée par Home Assistant. Chaîne : Home Assistant (entrée `music_assistant`) → MA → Polyfin (fournisseur Jellyfin, compte `svc-music-assistant`) → Sonos Salon, Bureau, Chambre principale, Salle de sport.

## Qui possède quoi

| Élément | Où | Remarque |
|---|---|---|
| Déploiement, réseau, routes | ce dossier | `networkpolicy.yaml` : Home Assistant (hostNetwork, vu comme `host`) et la Gateway arrivent sur 8095 ; flux audio sur 8097 pour les enceintes ; contrôle Cast 8008/8009/8443 vers le VLAN Media, preuve `scripts/ma-speaker-flow-proof.sh` (PRD-125) |
| Fournisseurs, utilisateurs, lecteurs, jetons de service | `reconcile/desired.json`, `reconcile/ma_reconcile.py` | CronJobs suspendus `ma-reconcile-plan`, `ma-reconcile-apply`, `ma-reconcile-resync`, `ma-sync` ; lancement manuel, voir le runbook |
| Compte Polyfin `svc-music-assistant` | homelab-infra, racine `polyfin` ; mot de passe dans Doppler `cluster/prd` (`APP_MA_POLYFIN_PASSWORD`) | non administrateur, masqué ; pas d'OIDC ni de Quick Connect côté MA |
| Jetons MA | Secrets natifs `ma-reconcile-token`, `ma-home-assistant-token` | aucun jeton dans Git ni dans Doppler ; registre sans valeur : `docs/operations/maison-token-registry.md` |
| Entrée HA `music_assistant` | Home Assistant, hors OpenTofu | HA garde son propre jeton MA : ne pas révoquer le jeton « Home Assistant » dans MA |
| Disponibilité des titres (`CanDownload`) | Polyfin, droit « Can download » du compte `svc-music-assistant` (homelab-infra) | aucun fichier de MA remplacé ; diagnostic : `docs/runbooks/music-assistant-polyfin.md` |
| Fuite de la clé Polyfin (`api_key`) | version de l'image (`deployment.yaml`) | MA 2.11.1 n'écrit plus la clé dans `provider_mappings[].url` (les lignes stockées par 2.10.x restent, voir le runbook) ; plancher de version : `tests/harness/ma-stable-version-contract-test.sh` ; exposition passée qualifiée dans `docs/runbooks/music-assistant-polyfin.md`, renouvellement de la clé décidé par Paul |

## Runbooks

- Réconciliation, `ma-sync`, jetons, recréation de l'entrée HA : `docs/runbooks/music-assistant-reconcile.md`.
- « No playable items found », Cilium, CDN TorBox : `docs/runbooks/music-assistant-polyfin.md`.
- Jouer depuis un agent : MCP natif de HA (`/api/mcp/assist`), voir Atlas, fiche `musique-maison`.
