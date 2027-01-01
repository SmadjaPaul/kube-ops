#!/usr/bin/env bash
# PLT-267: every CNPG Cluster in k8s/ must be listed in
# docs/operations/cnpg-cluster-inventory.md (shared cluster, written exception
# or consolidation candidate). A new Cluster is refused until a decision lists it.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
inventory="$repo_root/docs/operations/cnpg-cluster-inventory.md"
sparky="$repo_root/k8s/optional/sparkyfitness/database.yaml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

list_clusters() {
  # Fichiers du depot (suivis ou nouveaux), sans les caches de rendu ignores (charts/).
  # -z : sans lui, git met entre guillemets les noms non ASCII et ils seraient sautes.
  git -C "$repo_root" ls-files -z -co --exclude-standard -- 'k8s/*.yaml' 'k8s/*.yml' | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
    f="$repo_root/$f"
    [ -f "$f" ] || continue
    awk -v file="${f#"$repo_root"/}" '
      function flush() { if (kind == "Cluster" && api ~ /^postgresql\.cnpg\.io\// && name != "") print name " " file; kind = ""; api = ""; name = ""; inmeta = 0 }
      function val(v) { gsub(/^["\x27]|["\x27]$/, "", v); return v }
      /^---/ { flush(); next }
      /^kind:[ ]/ { kind = val($2) }
      /^apiVersion:[ ]/ { api = val($2) }
      /^metadata:/ { inmeta = 1; next }
      /^[^ #]/ { inmeta = 0 }
      inmeta && /^  name:[ ]/ && name == "" { name = val($2) }
      END { flush() }' "$f"
  done
}

# shellcheck disable=SC2016
declared() {
  sed -n 's/^| `\([^`]*\)` | .*/\1/p' "$inventory" | LC_ALL=C sort
}

# shellcheck disable=SC2016
# exceptions: at most 5 applications (Authentik, Immich, Matrix, Vaultwarden, SimpleLogin ; le 5e : decision de Paul, PRD-236)
exc_apps="$(sed -n 's/^| `[^`]*` | \([^|]*\) | exception .*/\1/p' "$inventory" | sed 's/ *$//' | LC_ALL=C sort -u)"
if [ "$(printf '%s\n' "$exc_apps" | grep -c .)" -gt 5 ]; then
  echo "ERROR: more than 5 CNPG exception applications (a 6th needs a decision by Paul):" >&2
  printf '%s\n' "$exc_apps" >&2
  exit 1
fi

# Sonde : un Cluster dans un fichier au nom non ASCII doit etre vu (depot jetable).
(
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  repo_root="$tmp/probe"
  mkdir -p "$repo_root/k8s"
  git init -q "$repo_root"
  printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Cluster\nmetadata:\n  name: sonde\n' >"$repo_root/k8s/é-probe.yaml"
  list_clusters | grep '^sonde ' >/dev/null
) || { echo "ERROR: un Cluster dans un fichier au nom non ASCII n'est pas vu." >&2; exit 1; }

list_clusters >"$tmp/found"
declared >"$tmp/declared"
bad=0
while read -r name file; do
  if ! grep -qxF "$name" "$tmp/declared"; then
    echo "ERROR: CNPG Cluster '$name' ($file) is not in docs/operations/cnpg-cluster-inventory.md." >&2
    echo "       New databases go into the shared cluster pg-shared (D-2026-11-13-02); a 5th exception needs Paul's decision." >&2
    bad=1
  fi
done <"$tmp/found"
if [ "$bad" -ne 0 ]; then exit 1; fi
# PLT-1074 : sparkyfitness-db. Sans borne, un slot remplit le disque ; avec une réplique, sans synchrone une bascule
# perd des transactions ; à une instance, le webhook CNPG refuse le bloc synchronous.
n="$(yq 'select(.kind == "Cluster") | .spec.instances' "$sparky")"
want="1GB/any/1/preferred"
[ "$n" != 1 ] || want="1GB///"
got="$(yq 'select(.kind == "Cluster") | .spec.postgresql | [.parameters.max_slot_wal_keep_size, .synchronous.method, .synchronous.number, .synchronous.dataDurability] | join("/")' "$sparky")"
[ "$got" = "$want" ] || { echo "ERROR: sparkyfitness-db ($n instance(s)) max_slot_wal_keep_size/synchronous = '$got', expected '$want'" >&2; exit 1; }
echo "CNPG_CLUSTER_ALLOWLIST=PASS ($(grep -c . "$tmp/found") clusters)"
