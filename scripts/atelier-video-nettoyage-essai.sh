#!/usr/bin/env bash
# PLT-1088 : supprime ce qu'un essai de restauration de l'atelier video a laisse dans l'ilot
# restore-atelier-video. Suppression de donnees : accord de Paul.
#
# Mode d'emploi : docs/operations/atelier-video-restauration-nettoyage.md
# Usage : bash scripts/atelier-video-nettoyage-essai.sh <nom du Restore> [--supprimer]
#
# Sans --supprimer : lit, controle, affiche ce qui serait fait, n'ecrit rien.
# Tous les appels passent par `just kubectl` de homelab-infra (HOMELAB_INFRA pour un autre emplacement).
# Au moindre doute (contexte, lecture ratee, reponse vide, deux volumes, volume partage) : arret.
# Compatible avec le bash 3.2 du Mac.
set -euo pipefail

ESPACE=restore-atelier-video
CONTEXTE=admin@homeops
NOEUDS=node/homeops-
PVC_DONNEES=atelier-video-donnees
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOMELAB_INFRA="${HOMELAB_INFRA:-$ROOT/../homelab-infra}"
ESSAIS="${NETTOYAGE_RELECTURES:-30}"
PAUSE="${NETTOYAGE_PAUSE_S:-10}"

stop() { echo "ARRET : $*" >&2; exit 1; }

essai="" agir=0
for argument in "$@"; do
  case "$argument" in
    --supprimer) agir=1 ;;
    -*) stop "option inconnue : $argument" ;;
    *) [ -z "$essai" ] || stop "un seul nom d'essai"; essai="$argument" ;;
  esac
done
[[ "$essai" =~ ^atelier-video-essai-[0-9]+$ ]] || stop "donner le nom du Restore (atelier-video-essai-N)"
command -v just >/dev/null || stop "just introuvable"
command -v jq >/dev/null || stop "jq introuvable"
[ -f "$HOMELAB_INFRA/.justfile" ] || stop "homelab-infra introuvable ($HOMELAB_INFRA) : definir HOMELAB_INFRA"

# stdin ferme : la recette ne doit pas consommer les listes lues par les boucles.
k() { (cd "$HOMELAB_INFRA" && just kubectl "$@" </dev/null); }

# Lecture dans $LU. Une commande en echec ou une reponse vide arrete tout : jamais un zero.
LU=""
lire() {
  LU="$(k "$@")" || stop "lecture ratee : $*"
  [ -n "$LU" ] || stop "reponse vide : $*"
}
lire_liste() {
  lire "$@" -o json
  jq -e '.items | type == "array"' >/dev/null <<<"$LU" || stop "reponse illisible : $*"
}

# Longhorn doit attribuer le volume choisi a l'ilot, et a lui seul. Vide ou illisible : arret.
attribution() {
  lire_liste get volumes.longhorn.io -n longhorn-system
  [ -z "$volume" ] || jq -e --arg e "$ESPACE" --arg v "$volume" \
    '[.items[] | select(.metadata.name == $v) | .status.kubernetesStatus.namespace] == [$e]' >/dev/null <<<"$LU" ||
    stop "le volume $volume n'est pas attribue a $ESPACE par Longhorn"
}

# --- Controles : tous avant la premiere ecriture -------------------------------------------------
lire config current-context
[ "$LU" = "$CONTEXTE" ] || stop "contexte « $LU », attendu $CONTEXTE (homelab)"
lire get nodes -o name
autres="$(grep -v "^$NOEUDS" <<<"$LU" || true)"
[ -z "$autres" ] || stop "noeuds hors homelab : $autres"
lire get namespace "$ESPACE" -o json
jq -e --arg e "$ESPACE" '.metadata.name == $e and .metadata.labels["backup.smadja.dev/restore-drill"] == "true"' \
  >/dev/null <<<"$LU" || stop "$ESPACE n'est pas l'ilot d'essai"

lire_liste get pv
PVS="$LU"
jq -e '.items | length > 0' >/dev/null <<<"$PVS" || stop "liste des PV vide"
candidats="$(jq -r --arg e "$ESPACE" '.items[] | select(.spec.claimRef.namespace == $e) | .metadata.name' <<<"$PVS")"
[ "$(grep -c . <<<"$candidats" || true)" -le 1 ] || stop "plusieurs PV dans l'ilot : $(tr '\n' ' ' <<<"$candidats")"
pv="$candidats" volume=""
if [ -n "$pv" ]; then
  fiche="$(jq -c --arg n "$pv" '.items[] | select(.metadata.name == $n)' <<<"$PVS")"
  jq -e --arg c "$PVC_DONNEES" '.spec.claimRef.name == $c' >/dev/null <<<"$fiche" ||
    stop "le PV $pv ne porte pas $PVC_DONNEES"
  volume="$(jq -r '.spec.csi.volumeHandle // ""' <<<"$fiche")"
  [ -n "$volume" ] || stop "le PV $pv n'a pas de volume"
  partage="$(jq -r --arg n "$pv" --arg v "$volume" \
    '.items[] | select(.metadata.name != $n and .spec.csi.volumeHandle == $v) | .metadata.name' <<<"$PVS")"
  [ -z "$partage" ] || stop "volume $volume partage avec : $partage"
fi
# Lu meme sans PV : la preuve finale en depend.
attribution

# Objets de l'essai, et eux seuls : « genre nom uid ».
objets() {
  local genre noms
  OBJETS=""
  for genre in persistentvolumeclaim pod configmap; do
    lire_liste get "$genre" -n "$ESPACE" -l "velero.io/restore-name=$essai"
    jq -e --arg e "$ESPACE" '.items | all(.metadata.namespace == $e)' >/dev/null <<<"$LU" ||
      stop "objet hors de $ESPACE"
    noms="$(jq -r --arg g "$genre" '.items[] | $g + " " + .metadata.name + " " + (.metadata.uid // "")' <<<"$LU")"
    [ -z "$noms" ] || OBJETS="$OBJETS$noms"$'\n'
  done
}
objets
A_SUPPRIMER="$OBJETS"

# Le PVC des donnees, s'il est la, doit etre celui de cet essai et porter le PV trouve.
lire_liste get persistentvolumeclaim -n "$ESPACE"
pvc="$(jq -c --arg c "$PVC_DONNEES" '.items[] | select(.metadata.name == $c)' <<<"$LU")"
if [ -n "$pvc" ]; then
  jq -e --arg s "$essai" '.metadata.labels["velero.io/restore-name"] == $s' >/dev/null <<<"$pvc" ||
    stop "$PVC_DONNEES vient d'un autre essai que $essai"
  jq -e --arg n "$pv" '(.spec.volumeName // "") == $n' >/dev/null <<<"$pvc" ||
    stop "$PVC_DONNEES est lie a un PV qui n'est pas dans la liste de l'ilot"
elif [ -n "$pv" ]; then
  # Sans PVC, rien ne dit de quel essai vient ce PV : ne jamais le passer en Delete.
  stop "le PV $pv n'a plus son PVC $PVC_DONNEES : essai d'origine inconnu, a traiter a la main"
fi

echo "Essai $essai, espace $ESPACE, contexte $CONTEXTE."
[ -z "$pv" ] || echo "PV $pv (volume $volume) : passer en Delete"
while read -r genre nom uid; do
  [ -z "$genre" ] || echo "supprimer $genre/$nom"
done <<<"$A_SUPPRIMER"
[ -n "$pv$A_SUPPRIMER" ] || echo "Rien a supprimer."
if [ "$agir" != 1 ]; then
  echo "Apercu seulement : rien n'a ete ecrit. Ajouter --supprimer pour agir."
  exit 0
fi

# --- Ecritures : la premiere erreur arrete ------------------------------------------------------
# Corps des suppressions (DeleteOptions) : un fichier, jamais stdin, pour qu'il ne parte pas vide en silence.
tmp="$(mktemp -d)"
nettoyer() { local rc=$?; rm -rf "$tmp"; exit "$rc"; }
trap nettoyer EXIT

# Arret apres le passage en Delete et avant la suppression du PVC des donnees : le PV revient en Retain.
remettre_retain() {
  trap - EXIT
  set +e
  rm -rf "$tmp"
  local relu
  k patch pv "$pv" --type merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
  relu="$(k get pv "$pv" -o json)"
  if jq -e '.spec.persistentVolumeReclaimPolicy == "Retain"' >/dev/null 2>&1 <<<"$relu"; then
    echo "PV $pv remis en Retain (relu)." >&2
  else
    echo "ATTENTION : PV $pv PAS confirme en Retain, il peut etre reste en Delete. A remettre a la main." >&2
  fi
  exit 1
}

if [ -n "$pv" ]; then
  trap remettre_retain EXIT
  k patch pv "$pv" --type merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' ||
    stop "le PV $pv n'est pas passe en Delete"
  lire get pv "$pv" -o json
  jq -e --arg e "$ESPACE" --arg v "$volume" '.spec.persistentVolumeReclaimPolicy == "Delete"
    and .spec.claimRef.namespace == $e and .spec.csi.volumeHandle == $v' >/dev/null <<<"$LU" ||
    stop "la relecture de $pv ne confirme pas Delete sur le volume de l'essai : rien n'est supprime"
fi
# Relu juste avant de supprimer : memes PV dans l'ilot, volume porte par lui seul, meme attribution.
lire_liste get pv
jq -e --arg e "$ESPACE" --arg n "$pv" --arg v "$volume" '
  [.items[] | select(.spec.claimRef.namespace == $e) | .metadata.name] == [$n | select(. != "")]
  and ($v == "" or [.items[] | select(.spec.csi.volumeHandle == $v) | .metadata.name] == [$n])' >/dev/null <<<"$LU" ||
  stop "les PV ont change : rien n'est supprime (verifier a la main la politique de $pv)"
attribution
# PVC d'abord (l'ordre de la liste), puis pods et ConfigMaps. --wait=false : un pod encore la
# retient le PVC, il part juste apres.
while read -r genre nom uid; do
  [ -z "$genre" ] && continue
  # Relu juste avant : le nom seul ne dit pas que c'est toujours l'objet liste.
  lire_liste get "$genre" -n "$ESPACE"
  objet="$(jq -c --arg n "$nom" '.items[] | select(.metadata.name == $n)' <<<"$LU")"
  [ -z "$objet" ] || jq -e --arg u "$uid" --arg s "$essai" \
    '$u != "" and .metadata.uid == $u and .metadata.labels["velero.io/restore-name"] == $s' >/dev/null <<<"$objet" ||
    stop "$genre/$nom a change depuis la liste (UID ou essai) : pas supprime"
  # A partir d'ici le volume doit partir : plus de retour en Retain.
  [ "$genre/$nom" != "persistentvolumeclaim/$PVC_DONNEES" ] || trap nettoyer EXIT
  [ -n "$objet" ] || continue
  # `kubectl delete <nom>` n'envoie aucune precondition : la requete est ecrite ici, et l'API refuse (409) si l'UID
  # n'est plus celui de la liste, meme si l'objet a ete remplace apres la relecture. Elle n'attend pas la disparition.
  jq -n --arg u "$uid" '{apiVersion: "v1", kind: "DeleteOptions", propagationPolicy: "Background",
    preconditions: {uid: $u}}' >"$tmp/options.json"
  k delete --raw "/api/v1/namespaces/$ESPACE/${genre}s/$nom" -f "$tmp/options.json" >/dev/null ||
    stop "suppression de $genre/$nom refusee ou ratee (UID $uid exige) : relire l'objet et la politique du PV"
done <<<"$A_SUPPRIMER"

# --- Preuve : relire jusqu'a zero ; une lecture ratee est un echec -------------------------------
tour=0
while :; do
  objets
  lire_liste get pv
  pvs_restants="$(jq -r --arg e "$ESPACE" --arg n "$pv" \
    '.items[] | select(.spec.claimRef.namespace == $e or .metadata.name == $n) | "pv " + .metadata.name' <<<"$LU")"
  lire_liste get volumes.longhorn.io -n longhorn-system
  jq -e '.items | length > 0' >/dev/null <<<"$LU" || stop "liste des volumes Longhorn vide : preuve impossible"
  volumes_restants="$(jq -r --arg e "$ESPACE" --arg v "$volume" '.items[]
    | select(.status.kubernetesStatus.namespace == $e or .metadata.name == $v) | "volume " + .metadata.name' <<<"$LU")"
  restant="$OBJETS$pvs_restants$volumes_restants"
  [ -z "$restant" ] && break
  tour=$((tour + 1))
  [ "$tour" -lt "$ESSAIS" ] || stop "il reste : $(tr '\n' ' ' <<<"$OBJETS$pvs_restants"$'\n'"$volumes_restants")"
  sleep "$PAUSE"
done
echo "PREUVE : ni PV, ni volume Longhorn, ni PVC, ni pod, ni ConfigMap de $essai dans $ESPACE."
