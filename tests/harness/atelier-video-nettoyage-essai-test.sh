#!/usr/bin/env bash
# PLT-1088 : le nettoyage de l'essai de restauration, sur un faux `just kubectl`. Aucun cluster.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/atelier-video-nettoyage-essai.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/infra"
touch "$work/infra/.justfile"

# Faux `just` : n'admet que `just kubectl`, lit et modifie des fichiers JSON, note les ecritures.
# Il consomme son stdin comme le ferait la vraie recette.
cat >"$work/bin/just" <<'FAUX'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = kubectl ] && [ -f .justfile ] || { echo "hors recette" >&2; exit 9; }
shift
cat >/dev/null
e="$ETAT"
appel="$*"
# `delete --raw <chemin> -f <corps>` : ramene a la forme « delete genre nom -n espace », la precondition a part.
precondition=""
if [ "${1:-} ${2:-}" = "delete --raw" ]; then
  [ "${4:-}" = -f ] && [ -s "${5:-}" ] || { echo "corps absent" >&2; exit 6; }
  precondition="$(jq -r '.preconditions.uid // ""' "$5")"
  IFS=/ read -r _ _ _ _ espace pluriel nom <<<"$3"
  set -- delete "${pluriel%s}" "$nom" -n "$espace"
  appel="$*"
fi
if [ -n "${FAUX_ECHEC_APRES:-}" ] && [ -s "$e/ecritures" ] && grep -q -- "$FAUX_ECHEC_APRES" <<<"$appel"; then exit 1; fi
if [ -n "${FAUX_ECHEC:-}" ] && grep -q -- "$FAUX_ECHEC" <<<"$appel"; then exit 1; fi
if [ -n "${FAUX_VIDE:-}" ] && grep -q -- "$FAUX_VIDE" <<<"$appel"; then exit 0; fi
selecteur=""
for a in "$@"; do case "$a" in velero.io/restore-name=*) selecteur="${a#*=}" ;; esac; done
muter() { jq "$2" "$e/$1.json" >"$e/$1.tmp" && mv "$e/$1.tmp" "$e/$1.json"; }
case "$appel" in
  "config current-context") cat "$e/contexte" ;;
  "get nodes -o name") cat "$e/noeuds" ;;
  "get namespace "*) cat "$e/namespace.json" ;;
  "get pv -o json") cat "$e/pv.json" ;;
  "get pv "*) jq --arg n "$3" '.items[] | select(.metadata.name == $n)' "$e/pv.json" ;;
  "get volumes.longhorn.io "*) cat "$e/volumes.json" ;;
  "get persistentvolumeclaim "* | "get pod "* | "get configmap "*)
    jq --arg s "$selecteur" '.items |= map(select($s == "" or .metadata.labels["velero.io/restore-name"] == $s))' "$e/$2.json" ;;
  "patch pv "*'"Retain"'*)
    echo "$appel" >>"$e/ecritures"
    [ -n "${FAUX_RETAIN_SANS_EFFET:-}" ] ||
      muter pv "(.items[] | select(.metadata.name == \"$3\") | .spec.persistentVolumeReclaimPolicy) = \"Retain\"" ;;
  "patch pv "*)
    echo "$appel" >>"$e/ecritures"
    # Objet remplace ou reetiquete entre la liste et la suppression.
    [ -z "${FAUX_UID_APRES:-}" ] ||
      muter persistentvolumeclaim "(.items[] | select(.metadata.name == \"$FAUX_UID_APRES\") | .metadata.uid) = \"autre\""
    [ -z "${FAUX_LABEL_APRES:-}" ] ||
      muter configmap '.items[1].metadata.labels["velero.io/restore-name"] = "atelier-video-essai-9"'
    [ -z "${FAUX_ABSENT_APRES:-}" ] || muter pod '.items = []'
    [ -n "${FAUX_PATCH_SANS_EFFET:-}" ] ||
      muter pv "(.items[] | select(.metadata.name == \"$3\") | .spec.persistentVolumeReclaimPolicy) = \"Delete\""
    [ -z "${FAUX_CLAIM_CHANGE:-}" ] ||
      muter pv "(.items[] | select(.metadata.name == \"$3\") | .spec.claimRef.namespace) = \"atelier-video\""
    # Changement concurrent entre le patch et la suppression.
    [ -z "${FAUX_PARTAGE_APRES:-}" ] ||
      muter pv '.items += [{"metadata":{"name":"pv-tard"},"spec":{"claimRef":{"namespace":"atelier-video","name":"x"},"csi":{"volumeHandle":"vol-essai"}}}]'
    [ -z "${FAUX_ATTRIBUTION_APRES:-}" ] ||
      muter volumes '(.items[] | select(.metadata.name == "vol-essai") | .status.kubernetesStatus.namespace) = "atelier-video"' ;;
  "delete "*)
    echo "$appel" >>"$e/ecritures"
    [ "$4 $5" = "-n restore-atelier-video" ] || exit 7
    echo "$precondition" >>"$e/preconditions"
    # Objet remplace entre la relecture et la suppression.
    [ "${FAUX_REMPLACE_AU_DELETE:-}" != "$3" ] ||
      muter "$2" "(.items[] | select(.metadata.name == \"$3\") | .metadata.uid) = \"uid-neuf\""
    if [ -n "$precondition" ] && ! jq -e --arg n "$3" --arg u "$precondition" \
      '.items | any(.metadata.name == $n and .metadata.uid == $u)' "$e/$2.json" >/dev/null; then
      echo "Conflict: the UID in the precondition does not match" >&2; exit 1
    fi
    [ -n "${FAUX_DELETE_SANS_EFFET:-}" ] && exit 0
    muter "$2" ".items |= map(select(.metadata.name != \"$3\"))"
    # Longhorn : PVC supprime et PV en Delete, le PV et son volume partent.
    if [ "$2" = persistentvolumeclaim ] && [ "$3" = atelier-video-donnees ]; then
      muter pv '.items |= map(select((.spec.claimRef.namespace == "restore-atelier-video" and .spec.persistentVolumeReclaimPolicy == "Delete") | not))'
      jq -e '.items | any(.metadata.name == "pv-essai")' "$e/pv.json" >/dev/null ||
        muter volumes '.items |= map(select(.metadata.name != "vol-essai"))'
    fi ;;
  *) echo "appel inconnu : $appel" >&2; exit 8 ;;
esac
FAUX
chmod +x "$work/bin/just"

objet() { # nom essai [volumeName]
  printf '{"metadata":{"name":"%s","uid":"uid-%s","namespace":"restore-atelier-video","labels":{"velero.io/restore-name":"%s"}},"spec":{"volumeName":"%s"}}' "$1" "$1" "$2" "${3:-}"
}
pv() { # nom espace claim volume
  printf '{"metadata":{"name":"%s"},"spec":{"claimRef":{"namespace":"%s","name":"%s"},"csi":{"volumeHandle":"%s"},"persistentVolumeReclaimPolicy":"Retain"}}' "$@"
}
PROD="$(pv pv-prod atelier-video atelier-video-donnees vol-prod)"
ESSAI_PV="$(pv pv-essai restore-atelier-video atelier-video-donnees vol-essai)"
N=atelier-video-essai-1

neuf() {
  ETAT="$work/etat"
  export ETAT
  rm -rf "$ETAT"
  mkdir "$ETAT"
  : >"$ETAT/ecritures"
  echo admin@homeops >"$ETAT/contexte"
  printf 'node/homeops-01\nnode/homeops-02\n' >"$ETAT/noeuds"
  echo '{"metadata":{"name":"restore-atelier-video","labels":{"backup.smadja.dev/restore-drill":"true"}}}' >"$ETAT/namespace.json"
  echo "{\"items\":[$PROD,$ESSAI_PV]}" >"$ETAT/pv.json"
  echo '{"items":[{"metadata":{"name":"vol-prod"},"status":{"kubernetesStatus":{"namespace":"atelier-video"}}},{"metadata":{"name":"vol-essai"},"status":{"kubernetesStatus":{"namespace":"restore-atelier-video"}}}]}' >"$ETAT/volumes.json"
  echo "{\"items\":[$(objet atelier-video-donnees $N pv-essai),$(objet atelier-video-modeles $N)]}" >"$ETAT/persistentvolumeclaim.json"
  echo "{\"items\":[$(objet atelier-video-abc-def $N)]}" >"$ETAT/pod.json"
  echo "{\"items\":[$(objet atelier-video-init-x $N),$(objet atelier-video-modele-v2 $N)]}" >"$ETAT/configmap.json"
}
lancer() {
  PATH="$work/bin:$PATH" HOMELAB_INFRA="$work/infra" NETTOYAGE_RELECTURES=2 NETTOYAGE_PAUSE_S=0 \
    bash "$SCRIPT" "$@" >"$work/sortie" 2>&1
}
rate() { echo "FAIL $1" >&2; cat "$work/sortie" >&2; exit 1; }
# Arret attendu, sans aucune ecriture. $1 = cas, $2 = texte attendu.
arret() {
  if lancer $N --supprimer; then rate "$1 : aurait du s'arreter"; fi
  grep -q -- "$2" "$work/sortie" || rate "$1 : message « $2 » absent"
  [ ! -s "$ETAT/ecritures" ] || rate "$1 : une ecriture est partie"
  cas=$((cas + 1))
}
cas=0

neuf; echo admin@oracle-a1 >"$ETAT/contexte"; arret "autre contexte" "contexte"
neuf; echo node/oke-1 >>"$ETAT/noeuds"; arret "autres noeuds" "hors homelab"
neuf; echo '{"metadata":{"name":"restore-atelier-video","labels":{}}}' >"$ETAT/namespace.json"; arret "espace sans marque" "pas l'ilot"
neuf; echo '{"metadata":{"name":"atelier-video","labels":{"backup.smadja.dev/restore-drill":"true"}}}' >"$ETAT/namespace.json"; arret "autre espace" "pas l'ilot"
for appel in "config current-context" "get nodes" "get namespace" "get pv" "get pod" "get configmap" "get persistentvolumeclaim" "get volumes"; do
  neuf; FAUX_ECHEC="$appel" arret "lecture ratee ($appel)" "lecture ratee"
  neuf; FAUX_VIDE="$appel" arret "reponse vide ($appel)" "reponse vide"
done
neuf; echo '{"items":[]}' >"$ETAT/pv.json"; arret "liste des PV vide" "liste des PV vide"
neuf; echo "{\"items\":[$PROD,$ESSAI_PV,$(pv pv-autre restore-atelier-video atelier-video-donnees vol-2)]}" >"$ETAT/pv.json"
arret "deux volumes candidats" "plusieurs PV"
neuf; echo "{\"items\":[$PROD,$ESSAI_PV,$(pv pv-partage atelier-video atelier-video-donnees-r1 vol-essai)]}" >"$ETAT/pv.json"
arret "volume partage" "partage avec : pv-partage"
neuf; echo "{\"items\":[$PROD,$(pv pv-essai restore-atelier-video autre vol-essai)]}" >"$ETAT/pv.json"; arret "mauvais PVC" "ne porte pas"
neuf; echo "{\"items\":[$PROD,$(pv pv-essai restore-atelier-video atelier-video-donnees "")]}" >"$ETAT/pv.json"; arret "volume vide" "n'a pas de volume"
neuf; echo "{\"items\":[$(objet atelier-video-donnees atelier-video-essai-9 pv-essai)]}" >"$ETAT/persistentvolumeclaim.json"
arret "PVC d'un autre essai" "autre essai"
neuf; echo "{\"items\":[$(objet atelier-video-modeles $N)]}" >"$ETAT/persistentvolumeclaim.json"
arret "PV sans PVC de donnees" "essai d'origine inconnu"
neuf; echo "{\"items\":[$PROD]}" >"$ETAT/pv.json"; arret "PVC lie sans PV dans l'ilot" "pas dans la liste"

# Attribution Longhorn du volume choisi : autre espace, vide, illisible, volume absent.
for filtre in '.status.kubernetesStatus.namespace = "atelier-video"' '.status.kubernetesStatus.namespace = ""' \
  'del(.status)' '.metadata.name = "vol-autre"'; do
  neuf
  jq "(.items[] | select(.metadata.name == \"vol-essai\")) |= ($filtre)" "$ETAT/volumes.json" >"$ETAT/v" && mv "$ETAT/v" "$ETAT/volumes.json"
  arret "attribution Longhorn ($filtre)" "attribue"
done

# Arguments : sans nom, nom libre, option inconnue.
for argument in "" "atelier-video" "atelier-video-essai-*" "--force"; do
  neuf
  if lancer ${argument:+"$argument"} --supprimer; then rate "argument « $argument » admis"; fi
  [ ! -s "$ETAT/ecritures" ] || rate "argument « $argument » : ecriture"
  cas=$((cas + 1))
done

# Apercu par defaut : liste tout, n'ecrit rien.
neuf
lancer $N || rate "apercu"
[ ! -s "$ETAT/ecritures" ] || rate "apercu : une ecriture est partie"
for attendu in "PV pv-essai" "configmap/atelier-video-modele-v2"; do grep -q "$attendu" "$work/sortie" || rate "apercu incomplet : $attendu"; done

# Ecriture du PV refusee, sans effet, ou claimRef change : aucune suppression.
for panne in FAUX_ECHEC=patch FAUX_PATCH_SANS_EFFET=1 FAUX_CLAIM_CHANGE=1; do
  neuf
  if (export "${panne?}"; lancer $N --supprimer); then rate "$panne : aurait du s'arreter"; fi
  if grep -q '^delete' "$ETAT/ecritures"; then rate "$panne : une suppression est partie"; fi
  cas=$((cas + 1))
done

# Relu juste avant la suppression : partage ou attribution change entre-temps, aucune suppression.
for panne in FAUX_PARTAGE_APRES=1 FAUX_ATTRIBUTION_APRES=1; do
  neuf
  if (export "${panne?}"; lancer $N --supprimer); then rate "$panne : aurait du s'arreter"; fi
  if grep -q '^delete' "$ETAT/ecritures"; then rate "$panne : une suppression est partie"; fi
  cas=$((cas + 1))
done

politique() { jq -r '.items[] | select(.metadata.name == "pv-essai") | .spec.persistentVolumeReclaimPolicy' "$ETAT/pv.json"; }

# Constat 1 : arret entre le passage en Delete et la premiere suppression : Retain remis et relu.
neuf
if FAUX_ATTRIBUTION_APRES=1 lancer $N --supprimer; then rate "retour Retain : aurait du s'arreter"; fi
[ "$(politique)" = Retain ] || rate "le PV reste en Delete apres un arret"
grep -q "remis en Retain (relu)" "$work/sortie" || rate "retour en Retain non dit"
cas=$((cas + 1))
neuf
if FAUX_ATTRIBUTION_APRES=1 FAUX_RETAIN_SANS_EFFET=1 lancer $N --supprimer; then rate "Retain sans effet : aurait du s'arreter"; fi
grep -q "PAS confirme en Retain" "$work/sortie" || rate "remise en Retain ratee non dite"
cas=$((cas + 1))
# PVC des donnees demande a la suppression : plus de retour en Retain.
neuf
if FAUX_ECHEC="delete persistentvolumeclaim atelier-video-donnees" lancer $N --supprimer; then rate "apres la demande : aurait du s'arreter"; fi
if grep -q '"Retain"' "$ETAT/ecritures"; then rate "Retain remis apres la demande de suppression"; fi
cas=$((cas + 1))

# Constat 2 : objet remplace ou reetiquete depuis la liste : pas supprime.
for couple in "FAUX_UID_APRES=atelier-video-donnees persistentvolumeclaim atelier-video-donnees" \
  "FAUX_LABEL_APRES=1 configmap atelier-video-modele-v2"; do
  read -r panne genre nom <<<"$couple"
  neuf
  if (export "${panne?}"; lancer $N --supprimer); then rate "$panne : aurait du s'arreter"; fi
  if grep -q "^delete $genre $nom " "$ETAT/ecritures"; then rate "$panne : objet change supprime"; fi
  grep -q "a change depuis la liste" "$work/sortie" || rate "$panne : motif non dit"
  cas=$((cas + 1))
done
# Objet deja parti : accepte, et pas de suppression par son nom.
neuf
FAUX_ABSENT_APRES=1 lancer $N --supprimer || rate "objet deja absent"
if grep -q '^delete pod' "$ETAT/ecritures"; then rate "suppression par nom d'un objet absent"; fi

# Objet remplace APRES la relecture : seule la precondition d'UID, verifiee par l'API, peut refuser.
for couple in "persistentvolumeclaim atelier-video-donnees" "pod atelier-video-abc-def"; do
  read -r genre nom <<<"$couple"
  neuf
  if FAUX_REMPLACE_AU_DELETE="$nom" lancer $N --supprimer; then rate "$nom remplace : aurait du s'arreter"; fi
  jq -e --arg n "$nom" '.items | any(.metadata.name == $n and .metadata.uid == "uid-neuf")' "$ETAT/$genre.json" >/dev/null ||
    rate "$nom : le remplacant a ete supprime"
  grep -q "refusee ou ratee" "$work/sortie" || rate "$nom : refus non dit"
  cas=$((cas + 1))
done

# Cas normal : ordre PV, PVC, reste ; preuve ; la production est intacte.
neuf
lancer $N --supprimer || rate "cas normal"
grep -q "^PREUVE" "$work/sortie" || rate "preuve absente"
[ "$(tr '\n' , <"$ETAT/preconditions")" = "uid-atelier-video-donnees,uid-atelier-video-modeles,uid-atelier-video-abc-def,uid-atelier-video-init-x,uid-atelier-video-modele-v2," ] ||
  rate "une suppression sans la precondition d'UID de son objet"
ordre="$(awk '{print $1 " " $2}' "$ETAT/ecritures" | tr '\n' ,)"
[ "$ordre" = "patch pv,delete persistentvolumeclaim,delete persistentvolumeclaim,delete pod,delete configmap,delete configmap," ] ||
  rate "ordre : $ordre"
if grep -qE -- '-n atelier-video( |$)|pv-prod|vol-prod' "$ETAT/ecritures"; then rate "la production est visee"; fi
jq -e '[.items[].metadata.name] == ["pv-prod"]' "$ETAT/pv.json" >/dev/null || rate "PV restants"

# Relance apres succes : zero ecriture, code 0.
: >"$ETAT/ecritures"
lancer $N --supprimer || rate "relance"
[ ! -s "$ETAT/ecritures" ] || rate "relance : une ecriture est partie"

# Relance apres une coupure : PV deja en Delete, PVC encore la.
neuf
if FAUX_ECHEC="delete persistentvolumeclaim" lancer $N --supprimer; then rate "coupure : aurait du s'arreter"; fi
if grep -qE '^delete (pod|configmap)' "$ETAT/ecritures"; then rate "coupure : a continue apres l'erreur"; fi
lancer $N --supprimer || rate "relance apres coupure"

# La preuve ne passe jamais sur un reste ou une lecture ratee.
neuf
if FAUX_DELETE_SANS_EFFET=1 lancer $N --supprimer; then rate "reste non signale"; fi
grep -q "il reste" "$work/sortie" || rate "message du reste"
for appel in "get volumes" "get pv -o" "get pod"; do
  neuf
  if FAUX_ECHEC_APRES="$appel" lancer $N --supprimer; then rate "preuve sur lecture ratee ($appel)"; fi
  if grep -q "^PREUVE" "$work/sortie"; then rate "preuve affichee sur lecture ratee ($appel)"; fi
done

echo "PASS atelier-video-nettoyage-essai ($cas cas d'arret)"
