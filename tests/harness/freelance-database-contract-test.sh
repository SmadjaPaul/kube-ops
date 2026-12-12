#!/usr/bin/env bash
# PLT-835 : contrat de la base `freelance` du cluster partage pg-shared-homelab, de son role et de
# son namespace consommateur. La base porte le journal d'intention de la procedure de brouillon
# (PRD-186) : elle existe avant l'application consommatrice, qui n'est pas deployee dans ce ticket.
# Le contrat verifie ici :
#   - la base `freelance` existe, proprietaire = role `freelance`, sur le cluster partage (aucun
#     nouveau cluster CNPG), `databaseReclaimPolicy: retain` ;
#   - le mot de passe du role est genere DANS le cluster (ESO Password, classe T1, CreatedOnce,
#     Orphan), jamais dans Doppler, et le meme nom de Secret porte partout (role, source, liste
#     blanche du lecteur, copie du namespace consommateur, Job d'isolation) ;
#   - le Job PostSync d'isolation retire CONNECT a PUBLIC sur la base ;
#   - l'entree du cluster n'est ouverte qu'au namespace consommateur `freelance` (port 5432), et ce
#     namespace existe, PSA restricted, jamais prune par Argo ;
#   - la copie du mot de passe dans le namespace consommateur lit `pg-freelance` par le store
#     k8s-databases, et rien d'autre ;
#   - aucun schema applicatif dans ce ticket (PRD-186 l'ajoutera, ce contrat evoluera avec lui) ;
#   - le dump quotidien du cluster (CronJob pg-shared-homelab-dump) couvre toute base, donc
#     `freelance` sans declaration par base.
#
# Statique : aucun acces cluster, aucun appel reseau, aucune valeur de secret lue (noms, kinds et
# politiques seulement). Les fixtures vivent en mktemp, rien n'est ecrit dans le depot, aucun port
# fixe. Un test qui ne s'auto-controle pas ne prouve rien : chaque fixture negative doit etre
# refusee, pour son propre code.
#
# Note yq v4 : une expression booleenne a plusieurs termes doit etre entierement parenthesee
# (`((.a == x) and (.b == y))`), sinon l'operande de droite est evalue dans le contexte du
# resultat de gauche et le resultat n'a plus de sens.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
command -v yq >/dev/null || { echo "ERROR: yq is required" >&2; exit 2; }
tmp="$(mktemp -d "${TMPDIR:-/tmp}/freelance-contract.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

app=k8s/applications/platform/freelance
db=k8s/infrastructure/database/pg-shared-homelab

check() { # <code> <commande...> : la commande doit reussir, sinon violation
  local code="$1"
  shift
  "$@" >/dev/null 2>&1 || echo "VIOLATION $code" >>"$tmp/violations.txt"
  return 0
}
absent() { # <code> <commande...> : la commande doit echouer (rien ne doit correspondre)
  local code="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    echo "VIOLATION $code" >>"$tmp/violations.txt"
  fi
  return 0
}
violation() { echo "VIOLATION $1" >>"$tmp/violations.txt"; }

analyze() { # <racine> : analyse l'arbre (reel ou fixture) et remplit $tmp/violations.txt
  local root="$1" f
  : >"$tmp/violations.txt"
  for f in "$app/networkpolicy.yaml" "$app/freelance-db-externalsecret.yaml" \
    "$db/freelance-database.yaml" "$db/pg-freelance.yaml" "$db/cluster.yaml" \
    "$db/eso-k8s-reader-rbac.yaml" "$db/dump-cronjob.yaml"; do
    [ -f "$root/$f" ] || { echo "VIOLATION file-missing $f" >>"$tmp/violations.txt"; return 0; }
  done

  # --- la base : proprietaire, cluster partage, retain, aucun nouveau cluster --------------------
  check db-missing yq eval-all -e 'select((.kind == "Database") and (.metadata.name == "freelance") and (.metadata.namespace == "databases"))' "$root/$db/freelance-database.yaml"
  check db-owner yq eval-all -e 'select((.kind == "Database") and (.metadata.name == "freelance")) | ((.spec.name == "freelance") and (.spec.owner == "freelance"))' "$root/$db/freelance-database.yaml"
  check db-cluster yq eval-all -e 'select((.kind == "Database") and (.metadata.name == "freelance")) | .spec.cluster.name == "pg-shared-homelab"' "$root/$db/freelance-database.yaml"
  check db-reclaim-policy yq eval-all -e 'select((.kind == "Database") and (.metadata.name == "freelance")) | .spec.databaseReclaimPolicy == "retain"' "$root/$db/freelance-database.yaml"
  absent no-new-cluster yq eval-all -e 'select(.kind == "Cluster")' "$root/$db/freelance-database.yaml"

  # --- le role : genere dans le cluster, jamais en Doppler, privileges minimales -----------------
  check role-missing yq eval-all -e 'select((.kind == "Cluster") and (.metadata.name == "pg-shared-homelab")) | [.spec.managed.roles[] | select(.name == "freelance")] | length == 1' "$root/$db/cluster.yaml"
  check role-privileges yq eval-all -e 'select((.kind == "Cluster") and (.metadata.name == "pg-shared-homelab")) | .spec.managed.roles[] | select(.name == "freelance") | ((.login == true) and (.superuser == false) and (.createdb == false) and (.createrole == false))' "$root/$db/cluster.yaml"
  check role-secret yq eval-all -e 'select((.kind == "Cluster") and (.metadata.name == "pg-shared-homelab")) | .spec.managed.roles[] | select(.name == "freelance") | .passwordSecret.name == "pg-freelance"' "$root/$db/cluster.yaml"

  # --- la source generee : forme (C), classe T1, CreatedOnce, Orphan, generateur Password -------
  check source-missing yq eval-all -e 'select((.kind == "ExternalSecret") and (.metadata.name == "pg-freelance") and (.metadata.namespace == "databases"))' "$root/$db/pg-freelance.yaml"
  # (la forme (C) : pas de store, pas de data, un dataFrom vers un generateur Password)
  check source-form yq eval-all -e 'select((.kind == "ExternalSecret") and (.metadata.name == "pg-freelance")) | ((.spec.secretStoreRef == null) and ((.spec.data // []) | length) == 0 and (.spec.dataFrom[0].sourceRef.generatorRef.name == "pg-freelance"))' "$root/$db/pg-freelance.yaml"
  check source-policy yq eval-all -e 'select((.kind == "ExternalSecret") and (.metadata.name == "pg-freelance")) | ((.spec.refreshPolicy == "CreatedOnce") and (.spec.target.creationPolicy == "Orphan") and (.spec.target.name == "pg-freelance"))' "$root/$db/pg-freelance.yaml"
  check source-class yq eval-all -e 'select((.kind == "ExternalSecret") and (.metadata.name == "pg-freelance")) | .metadata.annotations."kube-ops.io/secret-class" == "T1"' "$root/$db/pg-freelance.yaml"
  check source-username yq eval-all -e 'select((.kind == "ExternalSecret") and (.metadata.name == "pg-freelance")) | .spec.target.template.data.username == "freelance"' "$root/$db/pg-freelance.yaml"
  check source-generator yq eval-all -e 'select((.kind == "Password") and (.metadata.name == "pg-freelance") and (.metadata.namespace == "databases"))' "$root/$db/pg-freelance.yaml"

  # --- la liste blanche du lecteur : le nom de la source, la sentinelle conservee -----------------
  check reader-name yq eval-all -e 'select((.kind == "Role") and (.metadata.name == "eso-k8s-databases-reader")) | [.rules[0].resourceNames[]] | join(",") | test("(^|,)pg-freelance(,|$)")' "$root/$db/eso-k8s-reader-rbac.yaml"
  check reader-sentinel yq eval-all -e 'select((.kind == "Role") and (.metadata.name == "eso-k8s-databases-reader")) | [.rules[0].resourceNames[]] | join(",") | test("eso-k8s-sentinel-none")' "$root/$db/eso-k8s-reader-rbac.yaml"

  # --- l'isolation : Job PostSync qui retire CONNECT a PUBLIC -----------------------------------
  check isolation-missing yq eval-all -e 'select((.kind == "Job") and (.metadata.name == "pg-shared-homelab-freelance-isolation"))' "$root/$db/freelance-database.yaml"
  check isolation-hook yq eval-all -e 'select((.kind == "Job") and (.metadata.name == "pg-shared-homelab-freelance-isolation")) | .metadata.annotations."argocd.argoproj.io/hook" == "PostSync"' "$root/$db/freelance-database.yaml"
  check isolation-revoke grep -qE 'REVOKE CONNECT ON DATABASE freelance FROM PUBLIC' "$root/$db/freelance-database.yaml"
  check isolation-secret yq eval-all -e 'select((.kind == "Job") and (.metadata.name == "pg-shared-homelab-freelance-isolation")) | [.spec.template.spec.containers[].env[] | select(.valueFrom.secretKeyRef.name == "pg-freelance") | .valueFrom.secretKeyRef.key] | sort | join(",") == "password,username"' "$root/$db/freelance-database.yaml"

  # --- l'entree du cluster : le seul namespace consommateur --------------------------------------
  check ingress-missing yq eval-all -e 'select((.kind == "CiliumNetworkPolicy") and (.metadata.name == "pg-shared-homelab-freelance"))' "$root/$db/freelance-database.yaml"
  check ingress-endpoint yq eval-all -e 'select((.kind == "CiliumNetworkPolicy") and (.metadata.name == "pg-shared-homelab-freelance")) | .spec.endpointSelector.matchLabels."cnpg.io/cluster" == "pg-shared-homelab"' "$root/$db/freelance-database.yaml"
  check ingress-namespace yq eval-all -e 'select((.kind == "CiliumNetworkPolicy") and (.metadata.name == "pg-shared-homelab-freelance")) | [.spec.ingress[0].fromEndpoints[]?.matchLabels."k8s:io.kubernetes.pod.namespace" | select(. != null)] | sort | join(",") == "freelance"' "$root/$db/freelance-database.yaml"
  check ingress-port yq eval-all -e 'select((.kind == "CiliumNetworkPolicy") and (.metadata.name == "pg-shared-homelab-freelance")) | [.spec.ingress[0].toPorts[]?.ports[]?.port | tostring] | sort | join(",") == "5432"' "$root/$db/freelance-database.yaml"

  # --- le namespace consommateur : PSA restricted, jamais prune ------------------------------------
  check consumer-namespace yq eval-all -e 'select((.kind == "Namespace") and (.metadata.name == "freelance")) | .metadata.labels."pod-security.kubernetes.io/enforce" == "restricted"' "$root/$app/networkpolicy.yaml"
  check consumer-psa yq eval-all -e 'select((.kind == "Namespace") and (.metadata.name == "freelance")) | ((.metadata.labels."pod-security.kubernetes.io/audit" == "restricted") and (.metadata.labels."pod-security.kubernetes.io/warn" == "restricted"))' "$root/$app/networkpolicy.yaml"
  check consumer-prune yq eval-all -e 'select((.kind == "Namespace") and (.metadata.name == "freelance")) | .metadata.annotations."argocd.argoproj.io/sync-options" == "Prune=false,Delete=false"' "$root/$app/networkpolicy.yaml"
  check consumer-policy yq eval-all -e 'select((.kind == "CiliumNetworkPolicy") and (.metadata.name == "freelance-app"))' "$root/$app/networkpolicy.yaml"
  check consumer-egress yq eval-all -e 'select((.kind == "CiliumNetworkPolicy") and (.metadata.name == "freelance-app")) | [.spec.egress[]?.toEndpoints[]?.matchLabels."k8s:io.kubernetes.pod.namespace" | select(. != null)] | join(",") | test("databases")' "$root/$app/networkpolicy.yaml"

  # --- la copie du mot de passe dans le namespace consommateur (store k8s-databases) ---------------
  check copy-missing yq eval-all -e 'select((.kind == "ExternalSecret") and (.metadata.name == "freelance-db") and (.metadata.namespace == "freelance"))' "$root/$app/freelance-db-externalsecret.yaml"
  check copy-store yq eval-all -e 'select((.kind == "ExternalSecret") and (.metadata.name == "freelance-db")) | ((.spec.secretStoreRef.kind == "ClusterSecretStore") and (.spec.secretStoreRef.name == "k8s-databases") and (.spec.refreshInterval == "1h"))' "$root/$app/freelance-db-externalsecret.yaml"
  check copy-key yq eval-all -e 'select((.kind == "ExternalSecret") and (.metadata.name == "freelance-db")) | [.spec.data[].remoteRef.key] | sort | join(",") == "pg-freelance"' "$root/$app/freelance-db-externalsecret.yaml"
  absent no-other-store yq eval-all -e 'select(.kind == "ExternalSecret") | .spec.secretStoreRef.name == "doppler-cluster"' "$root/$app/freelance-db-externalsecret.yaml"

  # --- aucun schema applicatif dans ce ticket -----------------------------------------------------
  if grep -rqiE 'create +(table|schema|extension|type|index)' "$root/$app" "$root/$db/freelance-database.yaml" "$root/$db/pg-freelance.yaml" 2>/dev/null; then
    violation app-schema
  fi

  # --- le dump quotidien couvre toute base (pas de declaration par base) --------------------------
  check dump-generic grep -qE 'SELECT datname FROM pg_database' "$root/$db/dump-cronjob.yaml"
  # shellcheck disable=SC2016 # motif litteral du chemin objet de la dump
  check dump-object grep -qF 'pg-shared-homelab/$db/$stamp.dump' "$root/$db/dump-cronjob.yaml"

  sort -u "$tmp/violations.txt" -o "$tmp/violations.txt"
}

fixture() { # <racine> : copie les fichiers du contrat, chemins relatifs preserves
  local root="$1" f
  for f in "$app/networkpolicy.yaml" "$app/freelance-db-externalsecret.yaml" \
    "$db/freelance-database.yaml" "$db/pg-freelance.yaml" "$db/cluster.yaml" \
    "$db/eso-k8s-reader-rbac.yaml" "$db/dump-cronjob.yaml"; do
    mkdir -p "$root/$(dirname "$f")"
    cp "$repo_root/$f" "$root/$f" 2>/dev/null || true
  done
}

expect_refused() { # <code> <fichier> <sed-expression>
  local code="$1" file="$2" expression="$3"
  rm -rf "$tmp/bad"
  fixture "$tmp/bad"
  sed "$expression" "$repo_root/$file" >"$tmp/bad/$file"
  analyze "$tmp/bad" >/dev/null
  grep -q "^VIOLATION $code" "$tmp/violations.txt" ||
    { echo "SELF-TEST FAIL: the variant $code was not refused for the right reason:" >&2
      cat "$tmp/violations.txt" >&2; exit 1; }
}

analyze "$repo_root"
if [ -s "$tmp/violations.txt" ]; then
  cat "$tmp/violations.txt" >&2
  echo "FREELANCE_DATABASE=FAIL" >&2
  exit 1
fi

# Fixtures negatives : chaque code doit etre atteignable.
expect_refused "db-reclaim-policy" "$db/freelance-database.yaml" 's/databaseReclaimPolicy: retain/databaseReclaimPolicy: delete/'
expect_refused "db-owner" "$db/freelance-database.yaml" 's/^  owner: freelance$/  owner: miniflux/'
expect_refused "role-privileges" "$db/cluster.yaml" '/- name: freelance/,/createrole: false/ s/superuser: false/superuser: true/'
expect_refused "source-policy" "$db/pg-freelance.yaml" 's/refreshPolicy: CreatedOnce/refreshPolicy: Periodic/'
expect_refused "source-class" "$db/pg-freelance.yaml" 's/kube-ops.io\/secret-class: T1/kube-ops.io\/secret-class: T3/'
expect_refused "reader-name" "$db/eso-k8s-reader-rbac.yaml" 's/      - pg-freelance   # PLT-835: role dedie de la base freelance (journal PRD-186)//'
expect_refused "isolation-hook" "$db/freelance-database.yaml" 's/argocd.argoproj.io\/hook: PostSync/argocd.argoproj.io\/hook: Sync/'
expect_refused "isolation-revoke" "$db/freelance-database.yaml" 's/REVOKE CONNECT ON DATABASE freelance FROM PUBLIC/REVOKE CONNECT ON DATABASE miniflux FROM PUBLIC/'
expect_refused "ingress-namespace" "$db/freelance-database.yaml" 's/k8s:io.kubernetes.pod.namespace: freelance/k8s:io.kubernetes.pod.namespace: default/'
expect_refused "consumer-namespace" "$app/networkpolicy.yaml" 's/pod-security.kubernetes.io\/enforce: restricted/pod-security.kubernetes.io\/enforce: baseline/'
expect_refused "copy-key" "$app/freelance-db-externalsecret.yaml" 's/key: pg-freelance/key: pg-miniflux/'
expect_refused "app-schema" "$app/networkpolicy.yaml" 's/name: freelance-app/name: freelance-app\n# CREATE TABLE journal (id bigint)/'

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$0" || { echo "FREELANCE_DATABASE=FAIL reason=shellcheck" >&2; exit 1; }
fi

echo "FREELANCE_DATABASE=PASS (self-test ok, 12 fixtures negatives)"
