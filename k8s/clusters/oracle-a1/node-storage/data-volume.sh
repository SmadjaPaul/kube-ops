#!/bin/sh
# PLT-670 : monte le volume de donnees commun d'oracle-a1 sur l'hote, avec les outils de l'hote
# (nsenter dans le PID 1, aucun paquet installe). Contrat avec la racine Terraform oracle-a1 : un
# volume de bloc paravirtualise de 150 Gio exactement, sans chemin de peripherique stable garanti.
#
#   data-volume.sh run     boucle : formate (disque vierge seulement) et monte, puis surveille
#   data-volume.sh once    un seul passage
#   data-volume.sh check   readiness : monte en XFS okedata avec pquota (lecture seule)
#
# Codes de sortie de `once` et `check` : 0 pret ; 10 attente (aucun disque ou plusieurs) ;
# 20 arret sans ecriture (signature etrangere, sonde en erreur, etat inattendu).
#
# Invariant : au moindre doute, aucune ecriture sur un disque. Jamais `mkfs -f`, jamais de wipe,
# jamais de demontage.
set -u

HOST_EXEC="${HOST_EXEC-nsenter -t 1 -m -u -i -n -p --}"
MOUNT_POINT="${MOUNT_POINT:-/var/mnt/data}"
BASE_DIR="$MOUNT_POINT/openebs"
EXPECTED_BYTES="${EXPECTED_BYTES:-161061273600}" # 150 * 2^30
FS_LABEL="${FS_LABEL:-okedata}"
INTERVAL="${INTERVAL:-30}"

log() { echo "data-volume: $*" >&2; }

host() {
  # Decoupage volontaire : HOST_EXEC porte la commande nsenter et ses options.
  # shellcheck disable=SC2086
  $HOST_EXEC "$@"
}

# 0 = monte (ligne "source fstype options" sur stdout) ; 1 = pas monte ; 2 = sonde en erreur.
mount_line() {
  out=$(host findmnt -n -o SOURCE,FSTYPE,OPTIONS --mountpoint "$MOUNT_POINT" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
    printf '%s\n' "$out"
    return 0
  fi
  if [ "$rc" -eq 1 ] && [ -z "$out" ]; then return 1; fi
  log "findmnt en erreur (rc=$rc) : $out"
  return 2
}

# Le montage en place est-il exactement le volume attendu, avec le quota de projet ?
verify_mount() {
  line="$1"
  if [ "$(printf '%s\n' "$line" | wc -l | tr -d ' ')" != 1 ]; then
    log "STOP : plusieurs montages empiles sur $MOUNT_POINT"
    return 20
  fi
  src=$(printf '%s\n' "$line" | awk '{print $1}')
  fstype=$(printf '%s\n' "$line" | awk '{print $2}')
  opts=$(printf '%s\n' "$line" | awk '{print $3}')
  if [ "$fstype" != xfs ]; then
    log "STOP : $MOUNT_POINT est monte en '$fstype', pas en xfs"
    return 20
  fi
  case ",$opts," in
    *,prjquota,* | *,pquota,*) ;;
    *)
      log "STOP : $MOUNT_POINT monte sans pquota ($opts) ; XFS n'active pas le quota par remount"
      return 20
      ;;
  esac
  label=$(host blkid -p -s LABEL -o value "$src" 2>&1) || {
    log "STOP : etiquette de $src illisible"
    return 20
  }
  if [ "$label" != "$FS_LABEL" ]; then
    log "STOP : $src porte l'etiquette '$label', attendu '$FS_LABEL'"
    return 20
  fi
  size=$(host blockdev --getsize64 "$src" 2>&1) || {
    log "STOP : taille de $src illisible"
    return 20
  }
  if [ "$size" != "$EXPECTED_BYTES" ]; then
    log "STOP : $src fait $size octets, attendu $EXPECTED_BYTES"
    return 20
  fi
}

# Le point de montage vide devient immuable avant tout montage : volume absent = erreur d'ecriture,
# jamais une ecriture sur le disque systeme. L'attribut reste sur le repertoire apres un redemarrage.
prepare_mount_point() {
  host mkdir -p "$MOUNT_POINT" || {
    log "STOP : mkdir $MOUNT_POINT impossible"
    return 20
  }
  entries=$(host ls -A "$MOUNT_POINT" 2>&1) || {
    log "STOP : lecture de $MOUNT_POINT impossible"
    return 20
  }
  if [ -n "$entries" ]; then
    log "STOP : $MOUNT_POINT n'est pas monte et n'est pas vide (ecriture sur le disque systeme ?) ; examen manuel"
    return 20
  fi
  host chattr +i "$MOUNT_POINT" || {
    log "STOP : chattr +i $MOUNT_POINT impossible"
    return 20
  }
  attrs=$(host lsattr -d "$MOUNT_POINT" 2>&1) || {
    log "STOP : lsattr $MOUNT_POINT impossible"
    return 20
  }
  case "${attrs%% *}" in
    *i*) ;;
    *)
      log "STOP : $MOUNT_POINT n'est pas immuable apres chattr"
      return 20
      ;;
  esac
}

# Affiche les disques entiers candidats : taille exacte, pas le disque de /, sans partition ni
# volume empile, monte nulle part.
candidates() {
  root_src=$(host findmnt -n -v -o SOURCE /) || return 20
  [ -n "$root_src" ] || return 20
  ancestors=$(host lsblk -n -l -p -s -o NAME,TYPE "$root_src") || return 20
  root_disks=$(printf '%s\n' "$ancestors" | awk '$2 == "disk" {print $1}')
  if [ -z "$root_disks" ]; then
    log "STOP : disque systeme introuvable depuis $root_src"
    return 20
  fi
  disks=$(host lsblk -d -n -b -p -o NAME,SIZE,TYPE) || return 20
  for dev in $(printf '%s\n' "$disks" | awk -v s="$EXPECTED_BYTES" '$2 == s && $3 == "disk" {print $1}'); do
    if printf '%s\n' "$root_disks" | grep -qxF "$dev"; then
      log "ignore $dev : disque systeme"
      continue
    fi
    tree=$(host lsblk -n -l -p -o NAME "$dev") || return 20
    if [ "$tree" != "$dev" ]; then
      log "ignore $dev : partitions ou volumes empiles"
      continue
    fi
    mounts=$(host lsblk -n -l -o MOUNTPOINT "$dev") || return 20
    if [ -n "$(printf '%s' "$mounts" | tr -d '[:space:]')" ]; then
      log "ignore $dev : deja monte ailleurs"
      continue
    fi
    printf '%s\n' "$dev"
  done
}

# Affiche "ours" (XFS okedata) ou "blank" (aucune signature, prouve par blkid ET wipefs).
# Tout autre cas, dont une sonde en erreur : code 20, rien ne sera ecrit.
probe() {
  dev="$1"
  out=$(host blkid -p -o export "$dev" 2>&1)
  rc=$?
  case "$rc" in
    0)
      if printf '%s\n' "$out" | grep -qx 'TYPE=xfs' &&
        printf '%s\n' "$out" | grep -qx "LABEL=$FS_LABEL" &&
        ! printf '%s\n' "$out" | grep -q '^PTTYPE='; then
        echo ours
        return 0
      fi
      log "STOP : $dev porte deja une signature qui n'est pas XFS '$FS_LABEL'"
      return 20
      ;;
    2)
      # blkid sort en 2 quand il ne trouve rien, mais aussi sur certaines erreurs : seule une sortie
      # totalement muette compte comme "aucune signature".
      if [ -n "$out" ]; then
        log "STOP : blkid en erreur sur $dev : $out"
        return 20
      fi
      ;;
    *)
      log "STOP : blkid en erreur sur $dev (rc=$rc) : $out"
      return 20
      ;;
  esac
  sigs=$(host wipefs -n "$dev" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] || [ -n "$sigs" ]; then
    log "STOP : wipefs -n sur $dev (rc=$rc) signale : $sigs"
    return 20
  fi
  host dd if="$dev" of=/dev/null bs=1M count=4 >/dev/null 2>&1 || {
    log "STOP : $dev illisible"
    return 20
  }
  echo blank
}

ensure_base_dir() {
  host mkdir -p "$BASE_DIR" || {
    log "STOP : mkdir $BASE_DIR impossible"
    return 20
  }
}

reconcile() {
  line=$(mount_line)
  case $? in
    0)
      verify_mount "$line" || return 20
      ensure_base_dir
      return
      ;;
    1) ;;
    *) return 20 ;;
  esac

  prepare_mount_point || return 20

  found=$(candidates) || {
    log "STOP : inventaire des disques en erreur"
    return 20
  }
  count=$(printf '%s\n' "$found" | grep -c .)
  if [ "$count" -ne 1 ]; then
    log "attente : $count disque(s) candidat(s) de $EXPECTED_BYTES octets, il en faut exactement un"
    return 10
  fi

  state=$(probe "$found") || return 20
  if [ "$state" = blank ]; then
    log "formatage XFS ($FS_LABEL) de $found, disque sans aucune signature"
    # Sans -f : mkfs.xfs refuse de lui-meme un disque deja signe.
    host mkfs.xfs -L "$FS_LABEL" "$found" >&2 || {
      log "STOP : mkfs.xfs a echoue sur $found"
      return 20
    }
    state=$(probe "$found") || return 20
    [ "$state" = ours ] || {
      log "STOP : $found n'est pas reconnu apres formatage"
      return 20
    }
  fi

  host mount -t xfs -o pquota "$found" "$MOUNT_POINT" || {
    log "STOP : montage de $found impossible"
    return 20
  }
  line=$(mount_line) || {
    log "STOP : montage absent apres mount"
    return 20
  }
  verify_mount "$line" || return 20
  ensure_base_dir || return 20
  log "monte : $found sur $MOUNT_POINT (pquota)"
}

check() {
  line=$(mount_line)
  case $? in
    0) ;;
    1) return 10 ;;
    *) return 20 ;;
  esac
  verify_mount "$line" || return 20
  host test -d "$BASE_DIR" || return 20
}

case "${1:-}" in
  once) reconcile ;;
  check) check ;;
  run)
    trap 'exit 0' TERM INT
    while :; do
      reconcile
      sleep "$INTERVAL" &
      wait $!
    done
    ;;
  *)
    echo "usage: $0 run|once|check" >&2
    exit 2
    ;;
esac
