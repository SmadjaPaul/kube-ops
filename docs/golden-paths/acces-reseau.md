# Accès réseau — quoi choisir

Retour à la [page d'entrée](../golden-paths.md). Cible et DNS : [local-first](../../website/docs/local-first-network.md).

## Choisir

| Qui doit y accéder | À écrire |
|---|---|
| Le cluster seulement | un `Service`, aucune `HTTPRoute` |
| LAN, et Paul à distance par NetBird | `HTTPRoute` avec le parent `internal` (défaut) |
| Famille, amis ou professionnels depuis Internet | `internal` + `external`, **après** une application Cloudflare Access |
| Internet sans Access | seulement avec une décision écrite dans `decisions.md` |

Admin et maison : jamais `external`. Déclarer `admin: true` dans `app-test.yaml`. OKE : pas de `HTTPRoute`.

Attention : le DNS public a un joker vers le tunnel. Une route `external` est publique dès sa fusion.

## Publier une adresse

Suivre cet ordre (D-2026-12-23-02, D-2026-12-24-06). LAN et NetBird seulement : sans l'étape 1, sans `external` ni inventaire. `route-proof.sh` = `bash scripts/route-proof.sh`.

| # | Dépôt | À faire | Preuve avant l'étape suivante |
|---|---|---|---|
| 1 | homelab-infra | `access_family_apps` et `enable_access_family_apps` (`terraform/cloudflare/variables.tf`), apply ARC `cloudflare` | `route-proof.sh access <hôte>/ <hôte>/<api>` : 302 vers Access |
| 2 | kube-ops | retour OIDC dans le blueprint de l'app, fusion, puis 12 min ([convergence](../operations/authentik-access-model.md)) | `route-proof.sh oidc <client_id> <retour>` ; 400 = pas encore appliqué |
| 3 | kube-ops | une seule PR pour la route et le résolveur, après la preuve OIDC : `parentRefs` `internal` + `external` (namespace `gateway`), et le nom dans les cinq blocs du [résolveur](../../k8s/infrastructure/network/dns-exact-resolver/README.md) | `route-proof.sh lan <hôte>/`, puis `access` de nouveau ; sans 302, retirer `external` |
| 4 | homelab-infra, aussitôt | `split_dns_forward` (`terraform/unifi/variables.tf`), `scripts/plt149/expected_records.json` et son compte ; `public-routes-decisions.json` et `mise run public-routes` ; apply ARC `unifi` | `python3 scripts/plt149/check_resolver_nodata.py --via-unifi --names <hôte>` (kube-ops, depuis le LAN) |

- Depuis NetBird, le routeur `netbird-router` ne joint que les espaces listés dans `k8s/clusters/homelab/netbird-router/ciliumnetworkpolicy.yaml` (jambe « Gateway backend », cilium#47617) : sans l'espace de la nouvelle app et le port du conteneur dans cette liste, la Gateway répond 403 « Access denied » aux appareils NetBird. Ajouter l'espace dans la PR de l'étape 3 ; preuve : `hubble observe` sans `netbird-router ... DROPPED` (exemple : `resume`, PRD-176).
- ExternalDNS écrit seul l'enregistrement A. Le résolveur et la délégation UniFi sont deux listes à la main. NetBird : rien par application ([runbook](../operations/netbird-homelab-router.md)).
- Groupes admis : [modèle d'accès](../operations/authentik-access-model.md) (`local-only` est exclu). L'app garde son propre login.
- Exemples : `k8s/applications/tools/it-tools/http-route.yaml` (LAN ; backend KEDA à omettre sans scale-to-zero), `k8s/applications/catalog/grist` (Access et ancien nom, PR #3202).
- Qui fusionne : [factory-merge](../operations/factory-merge.md) « Qui merge quoi ».

## Renommer

Publier le nouveau nom par la suite ci-dessus. L'ancien garde sa route et son retour OIDC, sans nouvelle exposition.
- Étape 3, en plus : adresse publique de l'app, tuile, hôtes KEDA, sondes. Sur l'ancien nom, les pages renvoient (302) vers le nouveau ; les API et la synchronisation y restent servies, sans renvoi.
- Applications natives : elles ne passent pas la page Access. Les laisser sur l'ancien nom, ou changer le serveur sur chaque appareil.
- Passkeys : liées au nom d'hôte. Celles d'Authentik ne changent pas ; si l'app a les siennes, ne pas la renommer avant d'avoir vérifié qu'il n'en existe aucune.
- MCP : la cible de la passerelle garde l'ancien nom tant qu'il est servi.
- Chaque utilisateur se reconnecte une fois. Ancien nom interne : `route-proof.sh access <ancien>/=404`.

## Retirer, ou revenir en arrière

Ordre inverse : un nom délégué par UniFi mais absent du résolveur fait une boucle DNS.
1. homelab-infra : retirer le nom de `split_dns_forward` et des attendus, apply ARC `unifi`. La commande de l'étape 4 répond alors `name not delegated`.
2. kube-ops : retirer la route et le nom du résolveur, puis le retour OIDC, la sonde et la cible MCP.
3. homelab-infra, aussitôt : inventaire public. L'application Access reste (`prevent_destroy`).

Fermer Internet seulement : retirer le parent `external`, puis l'entrée d'inventaire ; l'adresse locale reste.

## Politique Cilium

- `networkpolicy.yaml` dans le dossier de l'app : `CiliumNetworkPolicy`, refus par défaut en entrée et en sortie, puis autorisations explicites.
- Depuis la Gateway : entrée `fromEntities: [host, remote-node, ingress]` sur le port du conteneur.
- Sortie : DNS (`kube-dns`, port 53), puis chaque dépendance par label et port. La destination a aussi besoin de sa règle d'entrée.
- KEDA : autoriser l'intercepteur (namespace `keda`). Exemple : `k8s/applications/catalog/mealie/networkpolicy.yaml`.
- Flux bloqué : [cilium-hubble](../../.agents/skills/cilium-hubble/SKILL.md), [egress-why](../runbooks/egress-why.md).

## Test et preuve

- Avant : `just app-test <app> <ns> --phase static`, `mise run check`.
- Après : `just app-test <app> <ns> --phase runtime`, un essai depuis l'origine visée et un essai refusé. Un rendu Git ne prouve pas l'accès.
