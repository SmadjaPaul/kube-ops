#!/usr/bin/env bash
# PLT-1074 : les sidecars Proxmox CSI gardent un bail tolérant à un etcd lent
# (60 s / 50 s / 10 s). Rendu Kustomize local, aucun accès cluster.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
work="$(mktemp -d "${TMPDIR:-/tmp}/controller-leases.XXXXXX")"
trap 'rm -rf "$work"' EXIT
yq -o=json -I=0 '.' "$(bash scripts/lib/render-cache.sh render k8s/infrastructure/storage/proxmox-csi)" |
  jq -s '.' >"$work/proxmox.json"

filter='[.[] | select(.kind == "Deployment") | .spec.template.spec.containers[]
    | select(.args | index("--leader-election")) | .args]
  | length == 3 and all(contains(["--leader-election-lease-duration=60s",
    "--leader-election-renew-deadline=50s", "--leader-election-retry-period=10s"]))'
jq -e "$filter" "$work/proxmox.json" >/dev/null || { echo "CONTROLLER_LEASES=FAIL proxmox-csi" >&2; exit 1; }
# Une liste `args` remplace celle du chart : l'attacher et le provisioner gardent ext4.
fstype='[.[] | select(.kind == "Deployment") | .spec.template.spec.containers[]
    | select(.name == "csi-attacher" or .name == "csi-provisioner") | .args]
  | length == 2 and all(index("--default-fstype=ext4") != null)'
jq -e "$fstype" "$work/proxmox.json" >/dev/null || { echo "CONTROLLER_LEASES=FAIL default-fstype" >&2; exit 1; }
for name in csi-attacher csi-provisioner; do
  jq "walk(if type == \"object\" and .name? == \"$name\" and has(\"args\")
    then .args -= [\"--default-fstype=ext4\"] else . end)" "$work/proxmox.json" >"$work/mutant.json"
  if jq -e "$fstype" "$work/mutant.json" >/dev/null; then
    echo "CONTROLLER_LEASES=FAIL mutant accepté default-fstype $name" >&2
    exit 1
  fi
done
for flag in lease-duration=60s renew-deadline=50s retry-period=10s; do
  jq "del(.. | strings | select(. == \"--leader-election-$flag\"))" "$work/proxmox.json" >"$work/mutant.json"
  if jq -e "$filter" "$work/mutant.json" >/dev/null; then
    echo "CONTROLLER_LEASES=FAIL mutant accepté $flag" >&2
    exit 1
  fi
done
echo "CONTROLLER_LEASES=PASS"
