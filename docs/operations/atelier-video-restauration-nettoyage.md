# Atelier vidéo : nettoyer l'essai de restauration

Complète [atelier-video-restauration.md](atelier-video-restauration.md), étape A. **C'est une suppression de données : accord de Paul à chaque fois.** L'accord donné pour l'essai ne la couvre pas.

L'îlot `restore-atelier-video` garde une copie du contenu de l'atelier : pod, PVC `atelier-video-donnees` et son volume, PVC `atelier-video-modeles` (`Pending`, attendu : aucun pod ne le monte, classe `WaitForFirstConsumer`), ConfigMaps. Le volume sort en `Retain` bien que sa classe d'essai soit en `Delete` : Velero 1.18.5 recopie la politique du volume d'origine ([`patchDynamicPVWithVolumeInfo`](https://github.com/vmware-tanzu/velero/blob/v1.18.5/pkg/controller/restore_finalizer_controller.go#L318), source lue). Supprimer le pod et le PVC seuls laisserait un PV et un volume Longhorn.

Ne **pas** faire ce nettoyage après l'étape B : la production utiliserait ce volume. Les noms des PVC sont les mêmes qu’en production : le script fixe le namespace de l’îlot et n’accepte pas d’autre cible.

## Commande

Depuis le clone principal de kube-ops, à côté de `homelab-infra` (sinon définir `HOMELAB_INFRA`) :

```bash
# Apercu : lit, controle, affiche ce qui serait supprime. N'ecrit rien.
bash scripts/atelier-video-nettoyage-essai.sh atelier-video-essai-1
# Apres accord de Paul et lecture de l'apercu :
bash scripts/atelier-video-nettoyage-essai.sh atelier-video-essai-1 --supprimer
```

**Ne pas lancer de restauration pendant un nettoyage.**

## Ce que fait le script

Il passe par `just kubectl`. Il s'arrête avant toute écriture si le contexte ou les nœuds ne sont pas ceux du homelab, si une lecture échoue ou rend vide, s'il y a plus d'un PV dans l'îlot, si le volume est partagé avec un autre PV, si Longhorn n’attribue pas le volume à `restore-atelier-video`, ou si le PVC vient d'un autre essai.

Puis il passe le PV en `Delete`, relit les PV et l’attribution du volume (arrêt si quelque chose a changé), et supprime les PVC, le pod et les ConfigMaps de l'essai, rien hors de `restore-atelier-video`.

- Avant chaque suppression, il relit l'objet : même UID et même étiquette `velero.io/restore-name`, sinon il s'arrête ; un objet déjà absent est accepté.
- La suppression elle-même exige cet UID (`DeleteOptions.preconditions.uid`, envoyé par `kubectl delete --raw`) : un objet remplacé après la relecture n'est pas supprimé, l'API refuse.
- S'il s'arrête après le passage en `Delete` et avant d'avoir demandé la suppression du PVC des données, il remet le PV en `Retain` et le relit ; s'il affiche `ATTENTION`, remettre `Retain` à la main avant toute autre action. Si la suppression de ce PVC est refusée, le PV reste en `Delete` : lire sa politique et l'objet avant toute autre action.

Il s'arrête à la première erreur et peut être relancé, y compris quand un objet a disparu entre la relecture et la suppression. Il finit par `PREUVE : ...` quand une relecture ne trouve ni PV, ni volume Longhorn, ni PVC, ni pod, ni ConfigMap de l'essai. Sans cette ligne, le nettoyage n'est pas fait.

Cas à traiter à la main : si le PVC des données est déjà parti et qu'un PV reste dans l'îlot, le script s'arrête sans rien écrire, car il ne peut plus savoir de quel essai vient ce PV. Si un nettoyage vient d'être coupé, attendre que Longhorn retire le PV, puis relancer.

## Preuve indépendante

Dans Grafana Cloud, toutes à `0` :

```promql
count(longhorn_volume_robustness{pvc_namespace="restore-atelier-video"}) or vector(0)
count(kube_pod_status_phase{namespace="restore-atelier-video"}) or vector(0)
count(kube_persistentvolumeclaim_status_phase{namespace="restore-atelier-video"}) or vector(0)
```

Témoins, au-dessus de `0` :

```promql
count(longhorn_volume_robustness{pvc_namespace="atelier-video"}) or vector(0)
count(kube_pod_status_phase{namespace="atelier-video"}) or vector(0)
count(kube_persistentvolumeclaim_status_phase{namespace="atelier-video"}) or vector(0)
```
