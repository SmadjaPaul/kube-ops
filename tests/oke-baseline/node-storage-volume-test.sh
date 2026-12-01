#!/usr/bin/env bash
# PLT-670 : tests de k8s/clusters/oracle-a1/node-storage/data-volume.sh avec de fausses commandes
# hote (aucun disque, aucun cluster, aucun privilege). Chaque cas verifie le code de sortie et les
# ecritures tentees (chattr, mkfs.xfs, mount).
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$root/k8s/clusters/oracle-a1/node-storage/data-volume.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
size=161061273600
bad=0

mkdir -p "$work/bin"
# Un seul faux binaire, aiguille par son nom ; l'etat vit dans $FAKE (un dossier par cas).
cat >"$work/bin/fake" <<'FAKE'
#!/usr/bin/env bash
cmd="$(basename "$0")"
last="${!#}"
d="$FAKE/dev$(printf '%s' "$last" | tr '/' '_')"
get() { cat "$1" 2>/dev/null || true; }
case "$cmd" in
  nsenter)
    [[ "$1 $2 $3 $4 $5 $6 $7 $8" == "-t 1 -m -u -i -n -p --" ]] || { echo "nsenter inattendu : $*" >&2; exit 98; }
    shift 8
    exec "$@" ;;
  findmnt)
    if [[ "$*" == *--mountpoint* ]]; then
      [[ -f $FAKE/findmnt_rc ]] && { echo "findmnt: boom" >&2; exit "$(get "$FAKE/findmnt_rc")"; }
      [[ -f $FAKE/mounted ]] || exit 1
      cat "$FAKE/mounted"
    else
      echo /dev/mapper/ocivolume-root
    fi ;;
  lsblk)
    case "$*" in
      *-s*NAME,TYPE*) printf '/dev/mapper/ocivolume-root lvm\n/dev/sda3 part\n%s disk\n' "$(get "$FAKE/rootdisk")" ;;
      *NAME,SIZE,TYPE*) cat "$FAKE/disks" ;;
      *MOUNTPOINT*) get "$d.mounts" ;;
      *) echo "$last"; get "$d.children" ;;
    esac ;;
  blkid)
    if [[ "$*" == *"-s LABEL"* ]]; then get "$d.label"; exit 0; fi
    [[ -f $d.blkid ]] && cat "$d.blkid"
    exit "$(cat "$d.blkid_rc" 2>/dev/null || echo 2)" ;;
  wipefs)
    [[ "$1" == -n && $# -eq 2 ]] || { echo "wipefs ecriture interdite : $*" >>"$FAKE/writes"; exit 99; }
    get "$d.wipefs"; exit "$(cat "$d.wipefs_rc" 2>/dev/null || echo 0)" ;;
  blockdev) cat "$d.size" 2>/dev/null || echo 161061273600 ;;
  dd) exit "$(cat "$FAKE/dd_rc" 2>/dev/null || echo 0)" ;;
  mkfs.xfs)
    echo "mkfs.xfs $*" >>"$FAKE/writes"
    printf 'DEVNAME=%s\nLABEL=okedata\nTYPE=xfs\n' "$last" >"$d.blkid"; echo 0 >"$d.blkid_rc"; echo okedata >"$d.label" ;;
  chattr) echo "chattr $*" >>"$FAKE/writes"; touch "$FAKE/immutable" ;;
  lsattr)
    if [[ -f $FAKE/immutable && ! -f $FAKE/chattr_noop ]]; then echo "----i--------- $last"; else echo "-------------- $last"; fi ;;
  mount)
    echo "mount $*" >>"$FAKE/writes"
    [[ -f $FAKE/immutable ]] || echo "mount avant chattr" >>"$FAKE/writes"
    dev="${*: -2:1}"
    printf '%s xfs %s\n' "$dev" "$(cat "$FAKE/mount_opts" 2>/dev/null || echo rw,relatime,prjquota)" >"$FAKE/mounted" ;;
  *) echo "commande inattendue : $cmd" >&2; exit 127 ;;
esac
FAKE
chmod +x "$work/bin/fake"
for c in nsenter findmnt lsblk blkid wipefs blockdev dd mkfs.xfs chattr lsattr mount; do ln -s fake "$work/bin/$c"; done

# Cas de base : disque systeme sda (50 Go, partitionne) et un disque vierge sdb de 150 Gio.
new_case() {
  name="$1"
  FAKE="$work/$name"
  mp="$FAKE/data"
  mkdir -p "$FAKE"
  : >"$FAKE/writes"
  echo /dev/sda >"$FAKE/rootdisk"
  printf '/dev/sda 53687091200 disk\n/dev/sdb %s disk\n' "$size" >"$FAKE/disks"
}
signature() { # <disque> <contenu blkid>
  printf '%b' "$2" >"$FAKE/dev_dev_$1.blkid"
  echo 0 >"$FAKE/dev_dev_$1.blkid_rc"
}
run() { # <mode>
  FAKE="$FAKE" MOUNT_POINT="$mp" PATH="$work/bin:$PATH" sh "$script" "$1" >"$FAKE/log" 2>&1
  rc=$?
}
ok() { echo "ok   $name : $1"; }
ko() { echo "FAIL $name : $1"; sed 's/^/     /' "$FAKE/log" "$FAKE/writes"; bad=1; }
expect_rc() { if [[ $rc -eq $1 ]]; then ok "code $1"; else ko "code $rc, attendu $1"; fi; }
wrote() { grep -q "^$1" "$FAKE/writes"; }
no_disk_write() { if wrote mkfs.xfs || wrote mount || wrote wipefs; then ko "ecriture disque ou montage"; else ok "aucun formatage ni montage"; fi; }

new_case blank
run once; expect_rc 0
if grep -qx "mkfs.xfs -L okedata /dev/sdb" "$FAKE/writes"; then ok "mkfs.xfs sans -f sur sdb"; else ko "mkfs inattendu"; fi
if grep -qx "mount -t xfs -o pquota /dev/sdb $mp" "$FAKE/writes" && ! wrote "mount avant"; then ok "monte avec pquota apres chattr"; else ko "montage inattendu"; fi
if [[ "$(head -1 "$FAKE/writes")" == "chattr +i $mp" && -d $mp/openebs ]]; then ok "chattr +i en premier, openebs cree"; else ko "ordre ou openebs"; fi
run check; expect_rc 0
: >"$FAKE/writes"; run once; expect_rc 0
if [[ ! -s $FAKE/writes ]]; then ok "second passage sans ecriture"; else ko "ecriture au second passage"; fi

new_case reboot
signature sdb 'DEVNAME=/dev/sdb\nLABEL=okedata\nTYPE=xfs\n'; echo okedata >"$FAKE/dev_dev_sdb.label"
run check; expect_rc 10
run once; expect_rc 0
if wrote mkfs.xfs; then ko "reformatage"; else ok "remonte sans formater"; fi

new_case aucun_disque
printf '/dev/sda 53687091200 disk\n' >"$FAKE/disks"
run once; expect_rc 10; no_disk_write
if wrote "chattr +i" && [[ ! -d $mp/openebs ]]; then ok "point de montage immuable, rien cree dedans"; else ko "point de montage"; fi
run check; expect_rc 10

new_case taille_voisine
printf '/dev/sda 53687091200 disk\n/dev/sdb %s disk\n' $((size - 512)) >"$FAKE/disks"
run once; expect_rc 10; no_disk_write

new_case deux_disques
printf '/dev/sda 53687091200 disk\n/dev/sdb %s disk\n/dev/sdc %s disk\n' "$size" "$size" >"$FAKE/disks"
run once; expect_rc 10; no_disk_write

new_case disque_systeme
echo /dev/sdb >"$FAKE/rootdisk"
run once; expect_rc 10; no_disk_write

new_case partitionne
echo /dev/sdb1 >"$FAKE/dev_dev_sdb.children"
run once; expect_rc 10; no_disk_write

new_case monte_ailleurs
echo /mnt/autre >"$FAKE/dev_dev_sdb.mounts"
run once; expect_rc 10; no_disk_write

new_case ext4
signature sdb 'DEVNAME=/dev/sdb\nTYPE=ext4\n'
run once; expect_rc 20; no_disk_write

new_case xfs_autre_etiquette
signature sdb 'DEVNAME=/dev/sdb\nLABEL=autre\nTYPE=xfs\n'
run once; expect_rc 20; no_disk_write

new_case table_de_partitions
signature sdb 'DEVNAME=/dev/sdb\nPTTYPE=gpt\n'
run once; expect_rc 20; no_disk_write

new_case blkid_erreur
echo 4 >"$FAKE/dev_dev_sdb.blkid_rc"
run once; expect_rc 20; no_disk_write

new_case blkid_ambigu
echo 8 >"$FAKE/dev_dev_sdb.blkid_rc"
run once; expect_rc 20; no_disk_write

new_case blkid_2_bavard
echo "blkid: error: /dev/sdb: Input/output error" >"$FAKE/dev_dev_sdb.blkid"
run once; expect_rc 20; no_disk_write

new_case wipefs_signature
echo "sdb 0x438 ext4" >"$FAKE/dev_dev_sdb.wipefs"
run once; expect_rc 20; no_disk_write

new_case wipefs_erreur
echo 1 >"$FAKE/dev_dev_sdb.wipefs_rc"
run once; expect_rc 20; no_disk_write

new_case illisible
echo 1 >"$FAKE/dd_rc"
run once; expect_rc 20; no_disk_write

new_case point_non_vide
mkdir -p "$mp/openebs"
run once; expect_rc 20; no_disk_write

new_case chattr_sans_effet
touch "$FAKE/chattr_noop"
run once; expect_rc 20; no_disk_write

new_case findmnt_erreur
echo 2 >"$FAKE/findmnt_rc"
run once; expect_rc 20; no_disk_write
run check; expect_rc 20

new_case sans_pquota
echo "/dev/sdb xfs rw,relatime,noquota" >"$FAKE/mounted"; echo okedata >"$FAKE/dev_dev_sdb.label"; mkdir -p "$mp/openebs"
run once; expect_rc 20; no_disk_write
run check; expect_rc 20

new_case montage_etranger
echo "/dev/sdb ext4 rw,prjquota" >"$FAKE/mounted"; mkdir -p "$mp/openebs"
run check; expect_rc 20

new_case monte_autre_etiquette
echo "/dev/sdb xfs rw,prjquota" >"$FAKE/mounted"; echo autre >"$FAKE/dev_dev_sdb.label"; mkdir -p "$mp/openebs"
run check; expect_rc 20

new_case sans_repertoire_openebs
echo "/dev/sdb xfs rw,prjquota" >"$FAKE/mounted"; echo okedata >"$FAKE/dev_dev_sdb.label"
run check; expect_rc 20

new_case option_perdue_au_montage
echo rw,relatime >"$FAKE/mount_opts"
run once; expect_rc 20
if [[ -d $mp/openebs ]]; then ko "openebs cree sans pquota"; else ok "openebs absent sans pquota"; fi

if grep -nE 'mkfs[^#]* -f|wipefs[^#]* -a|umount ' "$script" | grep -vE '^[0-9]+:[[:space:]]*#'; then name=source; echo "FAIL source : commande destructive"; bad=1; else echo "ok   source : ni mkfs -f, ni wipefs -a, ni umount"; fi

[[ $bad -eq 0 ]] && echo "NODE_STORAGE_VOLUME_TEST=PASS"
[[ $bad -eq 0 ]]
