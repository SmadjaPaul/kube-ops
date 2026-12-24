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

## Privé (LAN et NetBird)

- Route de l'app : `parentRefs` = `{ name: internal, namespace: gateway }`.
- DNS : ExternalDNS privé dérive le nom de la route. Aucune saisie par application.
- NetBird : rien par application. Routeur : `k8s/clusters/homelab/netbird-router` ([runbook](../operations/netbird-homelab-router.md)).
- Exemple : `k8s/applications/tools/it-tools/http-route.yaml` (backend KEDA : à omettre sans scale-to-zero).

## Internet derrière Cloudflare Access

Ordre obligatoire (D-2026-12-23-02) :
1. PR homelab-infra : ajouter l'app à `access_family_apps` et `enable_access_family_apps` (`terraform/cloudflare/variables.tf`), puis apply ARC.
2. Prouver depuis Internet que `https://<hôte>/` répond `302` vers `smadja.cloudflareaccess.com`.
3. Seulement ensuite, PR kube-ops : ajouter le parent `external`. Refaire le même test ; sans redirection, retirer la route.

- Groupes admis : [modèle d'accès](../operations/authentik-access-model.md) (`local-only` est exclu). L'app garde son propre login.
- Exemple : `k8s/applications/catalog/postmill/service-route.yaml` (PR #2993).
- Qui fusionne : [factory-merge](../operations/factory-merge.md) « Qui merge quoi ».
- Retour arrière : revert de la PR kube-ops d'abord. L'application Access reste (`prevent_destroy`).

## Politique Cilium

- `networkpolicy.yaml` dans le dossier de l'app : `CiliumNetworkPolicy`, refus par défaut en entrée et en sortie, puis autorisations explicites.
- Depuis la Gateway : entrée `fromEntities: [host, remote-node, ingress]` sur le port du conteneur.
- Sortie : DNS (`kube-dns`, port 53), puis chaque dépendance par label et port. La destination a aussi besoin de sa règle d'entrée.
- KEDA : autoriser l'intercepteur (namespace `keda`). Exemple : `k8s/applications/catalog/mealie/networkpolicy.yaml`.
- Flux bloqué : [cilium-hubble](../../.agents/skills/cilium-hubble/SKILL.md), [egress-why](../runbooks/egress-why.md).

## Test et preuve

- Avant : `just app-test <app> <ns> --phase static`, `mise run check`.
- Après : `just app-test <app> <ns> --phase runtime`, un essai depuis l'origine visée et un essai refusé. Un rendu Git ne prouve pas l'accès.
