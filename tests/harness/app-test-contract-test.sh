#!/usr/bin/env bash
# PLT-390 : contrat de scripts/app-test.sh (sortie CHECK/APP_TEST, codes, cas negatifs et positif).
# Hors ligne : fixtures generees dans un depot factice (APP_TEST_ROOT), faux kubectl-ro/rw.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/app-test-harness.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
for c in kustomize yq jq; do command -v "$c" >/dev/null || { echo "APP_TEST_CONTRACT=BLOCKED missing_tool=$c"; exit 2; }; done

fails=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }

root="$tmp/repo"
mkdir -p "$root/k8s/applications/fx" "$root/scripts/lib"
cp "$repo_root/renovate.json" "$root/renovate.json"
DIGEST="sha256:$(printf 'a%.0s' $(seq 64))"

# mk_app NAME : application conforme (positif). Les cas negatifs la derivent par sed/rm.
mk_app() {
  local d="$root/k8s/applications/fx/$1"; rm -rf "$d"; mkdir -p "$d"
  cat >"$d/kustomization.yaml" <<K
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources: [namespace.yaml, app.yaml, route.yaml, pvc.yaml, backup.yaml, netpol.yaml, monitor.yaml]
K
  cat >"$d/namespace.yaml" <<K
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels: { pod-security.kubernetes.io/enforce: restricted }
K
  cat >"$d/app.yaml" <<K
apiVersion: apps/v1
kind: Deployment
metadata: { name: $1, namespace: $1 }
spec:
  replicas: 1
  selector: { matchLabels: { app: $1 } }
  template:
    metadata: { labels: { app: $1 } }
    spec:
      securityContext: { runAsNonRoot: true, runAsUser: 1000, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: $1
          image: ghcr.io/example/$1@$DIGEST
          env:
            - { name: OIDC_AUTH_ENABLED, value: "true" }
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 32Mi }, limits: { cpu: 100m, memory: 64Mi } }
          readinessProbe: { httpGet: { path: /, port: 8080 } }
          livenessProbe: { httpGet: { path: /, port: 8080 } }
          volumeMounts: [{ name: data, mountPath: /data }]
      volumes: [{ name: data, persistentVolumeClaim: { claimName: $1-data } }]
---
apiVersion: v1
kind: Service
metadata: { name: $1, namespace: $1 }
spec: { selector: { app: $1 }, ports: [{ port: 80, targetPort: 8080 }] }
K
  cat >"$d/route.yaml" <<K
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: $1, namespace: $1 }
spec:
  parentRefs: [{ name: external, namespace: gateway }]
  hostnames: [$1.example.test]
  rules: [{ backendRefs: [{ name: $1, port: 80 }] }]
K
  cat >"$d/pvc.yaml" <<K
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: $1-data, namespace: $1 }
spec: { accessModes: [ReadWriteOnce], storageClassName: longhorn-fast, resources: { requests: { storage: 1Gi } } }
K
  cat >"$d/backup.yaml" <<K
apiVersion: velero.io/v1
kind: Schedule
metadata: { name: daily-$1, namespace: velero }
spec:
  schedule: "0 2 * * *"
  template: { includedNamespaces: [$1], defaultVolumesToFsBackup: true, storageLocation: r2 }
K
  cat >"$d/netpol.yaml" <<K
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: { name: $1, namespace: $1 }
spec:
  endpointSelector: {}
  ingress: [{ fromEntities: [ingress] }]
K
  cat >"$d/monitor.yaml" <<K
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata: { name: $1, namespace: $1 }
spec: { selector: { matchLabels: { app: $1 } }, endpoints: [{ port: http }] }
---
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: { name: $1, namespace: $1 }
spec: { groups: [{ name: $1, rules: [{ alert: Down, expr: "up == 0" }] }] }
K
}
app() { printf '%s' "$root/k8s/applications/fx/$1"; }
drop_file() { rm "$(app "$1")/$2"; sed -i.bak "s/, $2//" "$(app "$1")/kustomization.yaml"; }

# run_static NAME [args] : stdout dans $tmp/out, code dans $rc
run_static() {
  local n=$1; shift
  APP_TEST_ROOT="$root" bash "$repo_root/scripts/app-test.sh" "$n" "$n" --phase static "$@" >"$tmp/out" 2>"$tmp/err"
  rc=$?
}
expect() { # expect LABEL CHECK_ID STATUS RC
  local label=$1 id=$2 st=$3 want_rc=$4
  grep -q "^CHECK $id $st " "$tmp/out" || fail "$label: attendu CHECK $id $st ; obtenu: $(grep "^CHECK $id " "$tmp/out" || echo absent) | $(head -3 "$tmp/err")"
  [[ $rc == "$want_rc" ]] || fail "$label: code $rc, attendu $want_rc"
  case "$want_rc" in
    0) grep -q '^APP_TEST=PASS$' "$tmp/out" || fail "$label: APP_TEST=PASS absent" ;;
    1) grep -q '^APP_TEST=FAIL$' "$tmp/out" || fail "$label: APP_TEST=FAIL absent" ;;
    2) grep -q '^APP_TEST=BLOCKED$' "$tmp/out" || fail "$label: APP_TEST=BLOCKED absent" ;;
  esac
}

# --- positif -------------------------------------------------------------------------------
mk_app good; run_static good
expect "positif" oidc PASS 0
for id in exposure backup renovate observability selfheal network; do
  grep -q "^CHECK $id PASS " "$tmp/out" || fail "positif: $id pas PASS ($(grep "^CHECK $id " "$tmp/out"))"
done
[[ $(grep -c '^CHECK ' "$tmp/out") == 7 ]] || fail "positif: 7 lignes CHECK attendues"

# --- negatifs ------------------------------------------------------------------------------
mk_app noauth; sed -i.bak '/OIDC_AUTH_ENABLED/d' "$(app noauth)/app.yaml"; run_static noauth
expect "route externe sans auth" oidc FAIL 1

mk_app nodigest; sed -i.bak "s#@$DIGEST#:1.2.3#" "$(app nodigest)/app.yaml"; run_static nodigest
expect "image sans digest" renovate FAIL 1

mk_app nonetpol; drop_file nonetpol netpol.yaml; run_static nonetpol
expect "namespace sans NetworkPolicy" network FAIL 1

mk_app lb
cat >>"$(app lb)/app.yaml" <<K
---
apiVersion: v1
kind: Service
metadata: { name: lb-ext, namespace: lb }
spec: { type: LoadBalancer, selector: { app: lb }, ports: [{ port: 80 }] }
K
run_static lb; expect "Service LoadBalancer" exposure FAIL 1

mk_app nobackup; drop_file nobackup backup.yaml; run_static nobackup
expect "PVC sans Schedule Velero" backup FAIL 1

mk_app noprobe; sed -i.bak '/Probe:/d' "$(app noprobe)/app.yaml"; run_static noprobe
expect "sans probes (observability)" observability FAIL 1
grep -q '^CHECK selfheal FAIL ' "$tmp/out" || fail "sans probes: selfheal devrait aussi etre FAIL"

mk_app pdb; sed -i.bak 's/replicas: 1/replicas: 2/' "$(app pdb)/app.yaml"; run_static pdb
expect "replicas 2 sans PDB" selfheal FAIL 1

mk_app norootfs; sed -i.bak 's/readOnlyRootFilesystem: true/readOnlyRootFilesystem: false/' "$(app norootfs)/app.yaml"; run_static norootfs
expect "rootfs en ecriture" network FAIL 1

mk_app nomonitor; drop_file nomonitor monitor.yaml; run_static nomonitor
expect "sans ServiceMonitor" observability FAIL 1

# --- PLT-539 (1) : dossier sans workload -> selfheal SKIP avec la raison ; un vrai defaut reste FAIL ---
# Cas reel : agent-operator-access (Roles/RoleBindings seuls) et mastra-sandbox (Namespace, SA, Role,
# gabarits) ne declarent aucun workload : rien a auto-reparer, donc SKIP et non un PASS/REST vacants.
mk_app nowl
rm "$(app nowl)/app.yaml" "$(app nowl)/route.yaml" "$(app nowl)/pvc.yaml" "$(app nowl)/netpol.yaml"
cat >"$(app nowl)/rbac.yaml" <<K
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: nowl, namespace: nowl }
rules: []
K
printf 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources: [namespace.yaml, rbac.yaml, monitor.yaml]\n' >"$(app nowl)/kustomization.yaml"
run_static nowl
expect "dossier sans workload" selfheal SKIP 0
grep -q 'aucun workload' "$tmp/out" || fail "dossier sans workload: la raison du SKIP doit etre citee ($(grep '^CHECK selfheal' "$tmp/out"))"
# un vrai defaut reste en FAIL : un workload declare sans probes
mk_app nowlbad; sed -i.bak '/Probe:/d' "$(app nowlbad)/app.yaml"; run_static nowlbad
expect "vrai defaut selfheal (workload sans probes)" selfheal FAIL 1

# --- PLT-539 (2, statique) : la forward-auth d'un autre namespace n'efface pas l'exigence d'auth -----
# Une SecurityPolicy ne protege que sa cible : celle d'une autre app (meme nom de route, autre
# namespace) ne rend pas l'auth de cette app inutile.
mkdir -p "$root/k8s/infrastructure/network/policies"
cat >"$root/k8s/infrastructure/network/policies/kustomization.yaml" <<K
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources: [policy.yaml]
K
cat >"$root/k8s/infrastructure/network/policies/policy.yaml" <<K
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: tv-auth, namespace: autrens }
spec:
  targetRefs: [{ group: gateway.networking.k8s.io, kind: HTTPRoute, name: tv }]
K
mk_app polcollide
sed -i.bak 's/^metadata: { name: polcollide, namespace: polcollide }/metadata: { name: tv, namespace: polcollide }/' "$(app polcollide)/route.yaml"
sed -i.bak '/OIDC_AUTH_ENABLED/d' "$(app polcollide)/app.yaml"; run_static polcollide
expect "SecurityPolicy d'un autre namespace" oidc FAIL 1

# --- OKE (PLT-407, PLT-405) : Cilium est en chaining sur OKE (PLT-384), plus d'exemption : la politique reseau est exigee comme sur le homelab
mk_app oke; drop_file oke netpol.yaml; printf 'name: oke\nnamespace: oke\ncluster: oracle-a1\n' >"$(app oke)/argocd-app.oracle-a1.yaml"; run_static oke
expect "app OKE sans NetworkPolicy : refusee (plus d'exemption)" network FAIL 1
mk_app okepol; printf 'name: okepol\nnamespace: okepol\ncluster: oracle-a1\n' >"$(app okepol)/argocd-app.oracle-a1.yaml"; run_static okepol
expect "app OKE avec NetworkPolicy" network PASS 0
mk_app okebad; drop_file okebad netpol.yaml; printf 'name: okebad\nnamespace: okebad\ncluster: oracle-a1\n' >"$(app okebad)/argocd-app.oracle-a1.yaml"
sed -i.bak 's/readOnlyRootFilesystem: true/readOnlyRootFilesystem: false/' "$(app okebad)/app.yaml"; run_static okebad
expect "app OKE : securityContext toujours exige" network FAIL 1
mk_app homebis; printf 'name: homebis\nnamespace: homebis\n' >"$(app homebis)/argocd-app.yaml"; drop_file homebis netpol.yaml; run_static homebis
expect "app homelab (argocd-app.yaml) sans CiliumNetworkPolicy : inchange" network FAIL 1

# --- exceptions ----------------------------------------------------------------------------
mk_app exc1; printf 'auth: none\n' >"$(app exc1)/app-test.yaml"
sed -i.bak '/OIDC_AUTH_ENABLED/d' "$(app exc1)/app.yaml"; run_static exc1
{ grep -q '^CHECK exceptions FAIL ' "$tmp/out" && [[ $rc == 1 ]]; } || fail "auth: none sans raison doit etre FAIL (rc=$rc)"
mk_app exc2; printf 'auth: none\nexceptions:\n  auth: "outil public sans donnee"\n' >"$(app exc2)/app-test.yaml"
sed -i.bak '/OIDC_AUTH_ENABLED/d' "$(app exc2)/app.yaml"; run_static exc2
expect "auth: none avec raison" oidc SKIP 0
mk_app exc3; printf 'backup: none\nexceptions:\n  backup: "   "\n' >"$(app exc3)/app-test.yaml"; run_static exc3
grep -q '^CHECK exceptions FAIL ' "$tmp/out" || fail "exception a raison vide doit etre FAIL"
mk_app exc4; printf 'backup: none\nexceptions:\n  backup: "cache jetable"\n' >"$(app exc4)/app-test.yaml"
drop_file exc4 backup.yaml; run_static exc4
expect "backup: none avec raison" backup SKIP 0
mk_app exc5; printf 'admin: true\n' >"$(app exc5)/app-test.yaml"; run_static exc5
expect "app admin sur la gateway externe" exposure FAIL 1
mk_app exc6; printf 'exceptions:\n  network: "audit seulement"\n' >"$(app exc6)/app-test.yaml"
drop_file exc6 netpol.yaml; run_static exc6
expect "exception network avec raison" network SKIP 0
mk_app exc7; printf 'bogus: 1\n' >"$(app exc7)/app-test.yaml"; run_static exc7
grep -q '^CHECK exceptions FAIL ' "$tmp/out" || fail "cle inconnue doit etre FAIL"

# --- usage et BLOCKED ----------------------------------------------------------------------
APP_TEST_ROOT="$root" bash "$repo_root/scripts/app-test.sh" absente absente --phase static >"$tmp/out" 2>&1; rc=$?
{ [[ $rc == 2 ]] && grep -q '^APP_TEST=BLOCKED$' "$tmp/out"; } || fail "app inconnue doit etre BLOCKED/2 (rc=$rc)"
APP_TEST_ROOT="$root" bash "$repo_root/scripts/app-test.sh" good >/dev/null 2>&1; [[ $? == 2 ]] || fail "usage sans namespace doit sortir 2"
APP_TEST_ROOT="$root" bash "$repo_root/scripts/app-test.sh" good 'x;y' --phase static >/dev/null 2>&1; [[ $? == 2 ]] || fail "namespace invalide doit sortir 2"

# --- runtime avec faux kubectl-ro / kubectl-rw -----------------------------------------------
cp "$repo_root/scripts/app-test.sh" "$root/scripts/app-test.sh"
cp "$repo_root/scripts/lib/kube-read.sh" "$repo_root/scripts/lib/output-mode.sh" "$root/scripts/lib/"
bp=k8s/infrastructure/auth/authentik/extra/blueprints/apps-cloudflare.yaml
mkdir -p "$root/$(dirname "$bp")"; cp "$repo_root/$bp" "$root/$bp"
mkdir -p "$tmp/fake"
cat >"$tmp/fake-ro.sh" <<'FAKE_RO'
#!/usr/bin/env bash
[[ -z ${FAKE_FAIL:-} ]] || { echo "connection refused" >&2; exit 1; }
a="$*"; f=""
# pods-1.json, pods-2.json... : lectures successives des pods ; la derniere se repete
if [[ $a == *"get pods"* && -f $FAKE_DIR/pods-1.json ]]; then
  echo x >>"$FAKE_DIR/pods.log"; n=$(wc -l <"$FAKE_DIR/pods.log"); while [[ ! -f $FAKE_DIR/pods-$((n)).json ]]; do n=$((n - 1)); done
  [[ ! -f $FAKE_DIR/pods-fail-after || $(wc -l <"$FAKE_DIR/pods.log") -le $(cat "$FAKE_DIR/pods-fail-after") ]] || { echo "connection refused" >&2; exit 1; }
  cat "$FAKE_DIR/pods-$((n)).json"; exit 0
fi
if [[ $a == *"get --raw"* && -f $FAKE_DIR/up-late.json ]]; then mv "$FAKE_DIR/up-late.json" "$FAKE_DIR/up-next.json"; echo '{"status":"success","data":{"result":[]}}'; exit 0; fi
if [[ $a == *"get --raw"* && -f $FAKE_DIR/up-next.json ]]; then cat "$FAKE_DIR/up-next.json"; exit 0; fi
case "$a" in
  *"get namespace"*) f=ns ;; *"get pods"*) f=pods ;; *"get services"*) f=svc ;; *"get httproutes"*) f=routes ;;
  *"get pvc"*) f=pvc ;; *"get clusters.postgresql"*) f=cnpg ;; *"get backups.velero"*) f=vb ;;
  *"get backups.postgresql"*) f=cb ;; *"get scaledobjects"*) f=so ;; *"get --raw"*) f=up ;;
esac
if [[ -n $f && -f $FAKE_DIR/$f.json ]]; then cat "$FAKE_DIR/$f.json"; else echo 'Error from server (NotFound): not found' >&2; exit 1; fi
FAKE_RO
cat >"$tmp/fake-rw.sh" <<'FAKE_RW'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DIR/rw.log"
cp "$FAKE_DIR/pods-after.json" "$FAKE_DIR/pods.json"
FAKE_RW
cat >"$tmp/probe.sh" <<'FAKE_PROBE_SH'
#!/usr/bin/env bash
echo x >>"$FAKE_DIR/probe.log"
# FAKE_WAKE_AFTER : les N premieres sondes ne repondent pas (code FAKE_WAKE_CODE, 000 par defaut)
if [[ -n ${FAKE_WAKE_AFTER:-} ]] && (($(wc -l <"$FAKE_DIR/probe.log") <= FAKE_WAKE_AFTER)); then echo "${FAKE_WAKE_CODE:-000} "; exit 0; fi
if [[ -n ${FAKE_THEN_NODNS:-} ]]; then echo nodns; exit 0; fi
if [[ -n ${FAKE_NODNS_HOSTS:-} && " ${FAKE_NODNS_HOSTS} " == *" $1 "* ]]; then echo nodns; exit 0; fi
# FAKE_PROBE : code pour tout hostname ; FAKE_PROBE_HOSTS : hotnames qui repondent 200 (aucune auth)
if [[ -n ${FAKE_PROBE_HOSTS:-} && " ${FAKE_PROBE_HOSTS} " == *" $1 "* ]]; then echo "200 "; else echo "${FAKE_PROBE:-401 }"; fi
FAKE_PROBE_SH
chmod +x "$tmp/fake-ro.sh" "$tmp/fake-rw.sh" "$tmp/probe.sh"
export APP_TEST_CHAOS_INTERVAL=0 FAKE_DIR="$tmp/fake" KUBECTL_RO_SCRIPT="$tmp/fake-ro.sh" KUBECTL_RW_SCRIPT="$tmp/fake-rw.sh" APP_TEST_PUBLIC_PROBE="$tmp/probe.sh"

sponge_to() { local t; t="$(cat)"; printf '%s\n' "$t" >"$1"; }
now_minus_h() { jq -rn --argjson h "$1" '(now - $h * 3600) | todate'; }
A=good
rt_setup() { # [PSA enforce]
  echo "{\"metadata\":{\"name\":\"$A\",\"labels\":{\"pod-security.kubernetes.io/enforce\":\"${1:-restricted}\"}}}" >"$FAKE_DIR/ns.json"
  # un namespace PARTAGE : pods/routes/services/series d'une autre app (other), toutes en defaut
  jq -n --arg a "$A" '{items:[
    {metadata:{name:($a+"-abc-1"),labels:{app:$a},ownerReferences:[{kind:"ReplicaSet",name:($a+"-abc")}]},status:{phase:"Running",conditions:[{type:"Ready",status:"True"}],containerStatuses:[{name:$a,restartCount:0}]}},
    {metadata:{name:"other-xyz-1",labels:{app:"other"},ownerReferences:[{kind:"ReplicaSet",name:"other-xyz"}]},status:{phase:"Running",conditions:[{type:"Ready",status:"False"}],containerStatuses:[{name:"other",restartCount:9}]}}]}' >"$FAKE_DIR/pods.json"
  jq 'del(.items[1])' "$FAKE_DIR/pods.json" | sed "s/$A-abc-1/$A-abc-2/" >"$FAKE_DIR/pods-after.json"
  # apres chaos : l'autre app reste en defaut
  jq -s '.[0].items + [.[1].items[1]] | {items: .}' "$FAKE_DIR/pods-after.json" "$FAKE_DIR/pods.json" >"$FAKE_DIR/pods-after2.json" && mv "$FAKE_DIR/pods-after2.json" "$FAKE_DIR/pods-after.json"
  jq -n --arg a "$A" '{items:[{metadata:{name:$a},spec:{type:"ClusterIP"}},{metadata:{name:"other-lb"},spec:{type:"NodePort"}}]}' >"$FAKE_DIR/svc.json"
  jq -n --arg a "$A" '{items:[{metadata:{name:$a},spec:{parentRefs:[{name:"external"}],hostnames:[($a+".example.test")]}},
    {metadata:{name:"other"},spec:{parentRefs:[{name:"external"}],hostnames:["other.example.test"]}}]}' >"$FAKE_DIR/routes.json"
  echo '{"items":[{}]}' >"$FAKE_DIR/pvc.json"; echo '{"items":[]}' >"$FAKE_DIR/cnpg.json"
  jq -n --arg a "$A" --arg t "$(now_minus_h 5)" --arg o "$(now_minus_h 90)" '{items:[
    {status:{phase:"Completed",completionTimestamp:$t},metadata:{labels:{"velero.io/schedule-name":("daily-"+$a)}},spec:{includedNamespaces:[$a]}},
    {status:{phase:"Completed",completionTimestamp:$o},metadata:{labels:{"velero.io/schedule-name":"daily-other"}},spec:{includedNamespaces:[$a]}}]}' >"$FAKE_DIR/vb.json"
  jq -n --arg a "$A" '{status:"success",data:{result:[{metric:{job:$a,service:$a,pod:($a+"-abc-1")},value:[0,"1"]},{metric:{job:"monitoring/cnpg-instances",pod:"other-db-1"},value:[0,"0"]}]}}' >"$FAKE_DIR/up.json"
  rm -f "$FAKE_DIR/so.json" "$FAKE_DIR/rw.log"
}
run_rt() { # run_rt NS [args]
  local ns=$1; shift
  APP_TEST_ROOT="$root" bash "$root/scripts/app-test.sh" "$A" "$ns" --phase runtime "$@" >"$tmp/out" 2>"$tmp/err"; rc=$?
}
rt_setup; run_rt good
expect "runtime conforme" oidc PASS 0
grep -q '^DEPLOY_HEALTH=PASS$' "$tmp/out" || fail "runtime conforme: DEPLOY_HEALTH=PASS absent"
for id in exposure backup observability selfheal network; do
  grep -q "^CHECK $id PASS " "$tmp/out" || fail "runtime conforme: $id ($(grep "^CHECK $id " "$tmp/out"))"
done
grep -q '^CHECK renovate SKIP ' "$tmp/out" || fail "runtime seul: renovate doit etre SKIP"

rt_setup; FAKE_PROBE="200 " run_rt good; expect "GET sans cookie => 200" oidc FAIL 1
rt_setup; FAKE_PROBE="302 https://auth.smadja.dev/application/o/authorize/" run_rt good; expect "302 Authentik" oidc PASS 0
rt_setup; FAKE_PROBE="302 https://evil.example/" run_rt good; expect "302 hors Authentik" oidc FAIL 1
rt_setup; FAKE_PROBE="302 https://smadja.cloudflareaccess.com/cdn-cgi/access/login/x.smadja.dev?kid=1" run_rt good; expect "302 Access attendu: non sondee" oidc BLOCKED 2
grep -q '^CHECK oidc BLOCKED ACCESS ' "$tmp/out" || fail "302 Access: raison distincte absente"
rt_setup; FAKE_PROBE="302 https://other.cloudflareaccess.com/cdn-cgi/access/login/authentik" run_rt good; expect "302 Access autre equipe" oidc FAIL 1
rt_setup; FAKE_PROBE="302 https://smadja.cloudflareaccess.com.evil.example/cdn-cgi/access/login/x" run_rt good; expect "302 hote prefixe" oidc FAIL 1
rt_setup; jq '.items[0].spec.hostnames += ["z.example.test"]' "$FAKE_DIR/routes.json" | sponge_to "$FAKE_DIR/routes.json"
FAKE_NODNS_HOSTS=z.example.test FAKE_PROBE="302 https://smadja.cloudflareaccess.com/cdn-cgi/access/login/x" run_rt good; expect "Access + hostname sans DNS" oidc BLOCKED 2
grep -q '^CHECK oidc BLOCKED z.example.test sans DNS public; Cloudflare Access' "$tmp/out" || fail "Access + sans DNS: le DNS manquant doit etre cite en premier ($(grep '^CHECK oidc' "$tmp/out"))"

# --- reveil KEDA : attente reservee a une app a zero pod au depart --------------------------
asleep() { # zero pod de l'app (celui de l'autre app du namespace reste) + ScaledObject a zero
  rt_setup; jq '.items |= .[1:]' "$FAKE_DIR/pods.json" | sponge_to "$FAKE_DIR/pods.json"
  jq -n --argjson min "${1:-0}" --arg target "${2:-$A}" '{items:[{spec:{minReplicaCount:$min,scaleTargetRef:{name:$target}}}]}' >"$FAKE_DIR/so.json"
  # route externe vers l'intercepteur KEDA
  jq --arg a "$A" '(.items[] | select(.metadata.name == $a) | .spec.rules) = [{backendRefs:[{name:"keda-add-ons-http-interceptor-proxy",namespace:"keda",port:8080}]}]' "$FAKE_DIR/routes.json" | sponge_to "$FAKE_DIR/routes.json"
  rm -f "$FAKE_DIR/probe.log" "$FAKE_DIR"/pods-* "$FAKE_DIR/pods.log" "$FAKE_DIR"/up-*
}
woken_pod() { # READY RESTARTS : pod de l'app apres le reveil
  jq -n --arg a "$A" --arg r "$1" --argjson n "$2" '{metadata:{name:($a+"-new-1"),labels:{app:$a},ownerReferences:[{kind:"ReplicaSet",name:($a+"-new")}]},status:{phase:"Running",conditions:[{type:"Ready",status:$r}],containerStatuses:[{name:$a,restartCount:$n}]}}'
}
db_pod() { # READY : pod CNPG, proprietaire Cluster <app>-db
  jq -n --arg a "$A" --arg r "$1" '{metadata:{name:($a+"-db-1"),labels:{app:$a},ownerReferences:[{kind:"Cluster",name:($a+"-db")}]},status:{phase:"Running",conditions:[{type:"Ready",status:$r}],containerStatuses:[{name:"postgres",restartCount:0}]}}'
}
pods_seq() { # une liste JSON de pods par lecture
  local i=0 l; for l in "$@"; do i=$((i + 1)); jq -s '{items: .}' <<<"$l" >"$FAKE_DIR/pods-$i.json"; done
}
deploy() { grep -q "^DEPLOY_HEALTH=$2\$" "$tmp/out" || fail "$1 : DEPLOY_HEALTH=$2 attendu ; $(grep '^DEPLOY_HEALTH' "$tmp/out")"; }
probes() { wc -l <"$FAKE_DIR/probe.log" | tr -d ' '; }
export APP_TEST_WAKE_INTERVAL=0
asleep; FAKE_WAKE_AFTER=3 run_rt good; expect "reveil lent (000)" oidc PASS 0
grep -qE '^CHECK oidc PASS .*\(reveil KEDA: [0-9]+ s\)$' "$tmp/out" || fail "le temps de reveil doit etre affiche"
[[ $(probes) == 4 ]] || fail "reveil lent : 4 sondes attendues ($(probes))"
asleep; FAKE_WAKE_AFTER=2 FAKE_WAKE_CODE=503 run_rt good; expect "reveil lent (503)" oidc PASS 0
# Fenetre de 5 s : une sonde lente sur un runner charge laisse encore la place d une seconde.
asleep; APP_TEST_WAKE_INTERVAL=1 APP_TEST_WAKE_MAX=5 FAKE_PROBE="000 " run_rt good; expect "jamais de reponse" oidc FAIL 1
grep -qE '^CHECK oidc FAIL .*000 inattendu \(KEDA a zero: aucune reponse en [0-9]+ s\)$' "$tmp/out" || fail "l'attente doit etre affichee dans le FAIL"
(($(probes) >= 2)) || fail "jamais de reponse : la sonde doit etre rejouee"
asleep; FAKE_WAKE_AFTER=1 FAKE_PROBE="200 " run_rt good; expect "reveil puis 200 sans cookie" oidc FAIL 1
once() { [[ $(probes) == 1 ]] || fail "$1 : une seule sonde attendue ($(probes))"; }
rt_setup; rm -f "$FAKE_DIR/probe.log"; FAKE_WAKE_AFTER=1 run_rt good; expect "app eveillee sans reponse" oidc FAIL 1; once "app eveillee"
asleep; rm "$FAKE_DIR/so.json"; FAKE_WAKE_AFTER=1 run_rt good; expect "zero pod sans KEDA" oidc FAIL 1; once "zero pod sans KEDA"
asleep 1; FAKE_WAKE_AFTER=1 run_rt good; expect "KEDA sans mise a zero" oidc FAIL 1; once "KEDA sans mise a zero"
asleep 0 other; FAKE_WAKE_AFTER=1 run_rt good; expect "ScaledObject d'une autre app" oidc FAIL 1; once "ScaledObject d'une autre app"
asleep; rm "$FAKE_DIR/pods.json"; FAKE_WAKE_AFTER=1 run_rt good; expect "pods illisibles" oidc FAIL 1; once "pods illisibles"
asleep; FAKE_WAKE_AFTER=1 FAKE_THEN_NODNS=1 APP_TEST_WAKE_INTERVAL=1 APP_TEST_WAKE_MAX=2 run_rt good
expect "nodns pendant le reveil : le dernier code reste" oidc FAIL 1; grep -q '^CHECK oidc FAIL .* 000 inattendu' "$tmp/out" || fail "nodns ne doit pas remplacer le dernier code"
# Resolution publique : la vraie sonde avec un curl factice. FAKE_DNS : une reponse par essai du resolveur
# (la derniere se repete) ; ok = une adresse, none = NOERROR sans adresse, nx = NXDOMAIN, fail = pas de reponse.
mkdir -p "$tmp/dnsbin"
cat >"$tmp/dnsbin/curl" <<'FAKE_CURL'
#!/usr/bin/env bash
if [[ "$*" != *cloudflare-dns.com/dns-query* ]]; then printf '%s' "${FAKE_PROBE:-401 }"; exit 0; fi
echo x >>"$FAKE_DIR/dns.log"
read -ra seq <<<"$FAKE_DNS"; n=$(($(wc -l <"$FAKE_DIR/dns.log") - 1)); ((n < ${#seq[@]})) || n=$((${#seq[@]} - 1))
case "${seq[n]}" in
  ok) echo '{"Status":0,"Answer":[{"type":1,"data":"192.0.2.10"}]}' ;;
  none) echo '{"Status":0}' ;;
  nx) echo '{"Status":3}' ;;
  servfail) echo '{"Status":2}' ;;
  html) echo '<html>502</html>' ;;
  *) exit 28 ;;
esac
FAKE_CURL
chmod +x "$tmp/dnsbin/curl"
run_dns() { # run_dns "REPONSES" : app eveillee, resolveur factice
  rt_setup; rm -f "$FAKE_DIR/dns.log"
  APP_TEST_PUBLIC_PROBE="" APP_TEST_DNS_INTERVAL=0 FAKE_DNS="$1" PATH="$tmp/dnsbin:$PATH" run_rt good
}
dns_reads() { [[ $(wc -l <"$FAKE_DIR/dns.log" | tr -d ' ') == "$2" ]] || fail "$1 : $2 lecture(s) DNS attendue(s) ($(wc -l <"$FAKE_DIR/dns.log"))"; }
run_dns "ok"; expect "DNS public present" oidc PASS 0; dns_reads "DNS present" 1
run_dns "fail ok"; expect "resolveur muet une fois" oidc PASS 0; dns_reads "resolveur muet une fois" 2
run_dns "servfail html ok"; expect "SERVFAIL puis page d'erreur" oidc PASS 0; dns_reads "SERVFAIL puis page d'erreur" 3
FAKE_PROBE="200 " run_dns "fail ok"; expect "un nouvel essai DNS ne cache pas un defaut" oidc FAIL 1
run_dns "fail"; expect "resolveur injoignable" oidc BLOCKED 2; dns_reads "resolveur injoignable" 3
grep -q '^CHECK oidc BLOCKED resolveur DNS public injoignable' "$tmp/out" || fail "le resolveur injoignable doit etre nomme"
for r in none nx; do
  run_dns "$r"; expect "adresse absente ($r)" oidc BLOCKED 2; dns_reads "adresse absente ($r)" 1
  grep -q '^CHECK oidc BLOCKED .* sans DNS public' "$tmp/out" || fail "adresse absente ($r) : message attendu"
done
# App admin : sans reponse du resolveur, l'absence d'exposition n'est pas prouvee.
printf 'admin: true\n' >"$(app good)/app-test.yaml"
run_dns "fail"; grep -q '^CHECK exposure BLOCKED resolveur DNS public injoignable' "$tmp/out" || fail "app admin, resolveur injoignable : BLOCKED attendu ($(grep '^CHECK exposure' "$tmp/out"))"
run_dns "nx"; grep -q '^CHECK exposure PASS app admin' "$tmp/out" || fail "app admin sans adresse publique : PASS attendu ($(grep '^CHECK exposure' "$tmp/out"))"
run_dns "ok"; grep -q '^CHECK exposure FAIL ' "$tmp/out" || fail "app admin qui repond : FAIL attendu ($(grep '^CHECK exposure' "$tmp/out"))"
rm "$(app good)/app-test.yaml"
# base CNPG toujours allumee, app a zero : la veille est vue
mk_app dbapp; printf -- '---\napiVersion: postgresql.cnpg.io/v1\nkind: Cluster\nmetadata: { name: dbapp-db, namespace: dbapp }\nspec: { instances: 1 }\n' >>"$(app dbapp)/app.yaml"
A=dbapp
asleep; pods_seq "$(db_pod True)" "$(db_pod True)$(woken_pod True 0)"; FAKE_WAKE_AFTER=2 run_rt dbapp
grep -q '^CHECK oidc PASS .*reveil KEDA' "$tmp/out" || fail "base allumee, app a zero : reveil attendu ; $(grep '^CHECK oidc' "$tmp/out")"
grep -q '^CHECK selfheal PASS 2 pod(s) Ready' "$tmp/out" || fail "les pods doivent etre relus apres le reveil ; $(grep '^CHECK selfheal' "$tmp/out")"
asleep; pods_seq "$(db_pod True)$(woken_pod True 0)"; rm -f "$FAKE_DIR/probe.log"; FAKE_WAKE_AFTER=1 run_rt dbapp; once "base et app allumees"
asleep; pods_seq "$(db_pod True)" "$(db_pod False)$(woken_pod True 0)"; run_rt dbapp; expect "base cassee pendant le reveil" selfheal FAIL 1; deploy "base cassee" FAIL
A=good
# serveur toujours allume avec route directe, annexe KEDA a zero (Immich) : aucune attente
mk_app twin; sed -n '1,/^---$/p' "$(app twin)/app.yaml" | sed '$d; s/name: twin, namespace: twin/name: twin-ml, namespace: twin/; s/app: twin }/app: twin-ml }/g' >"$tmp/ml.yaml"; { echo ---; cat "$tmp/ml.yaml"; } >>"$(app twin)/app.yaml"
A=twin; direct() { asleep 0 twin-ml; jq '(.items[].spec.rules) = [{backendRefs:[{name:"twin",port:80}]}]' "$FAKE_DIR/routes.json" | sponge_to "$FAKE_DIR/routes.json"; pods_seq "$(woken_pod True 0)"; }
direct; FAKE_WAKE_AFTER=1 FAKE_WAKE_CODE=502 run_rt twin; grep -q '^CHECK oidc FAIL .* 502 inattendu' "$tmp/out" || fail "serveur allume, annexe en veille : FAIL attendu ; $(grep '^CHECK oidc' "$tmp/out")"; once "serveur allume, annexe en veille"
# controle : la meme app routee vers KEDA est bien vue en veille
asleep 0 twin-ml; pods_seq "$(woken_pod True 0)"; FAKE_WAKE_AFTER=1 run_rt twin; [[ $(probes) == 2 ]] || fail "annexe routee par KEDA : 2 sondes attendues ($(probes))"
A=good
# apres le reveil, les pods demarres sont juges
asleep; pods_seq "" "$(woken_pod False 0)" "$(woken_pod True 0)"; run_rt good; expect "pod Ready apres attente" selfheal PASS 0; deploy "pod Ready apres attente" PASS
asleep; pods_seq "" "$(woken_pod False 0)" "$(woken_pod False 2)"; run_rt good; expect "boucle de redemarrages" selfheal FAIL 1; deploy "boucle de redemarrages" FAIL
grep -q '^CHECK selfheal FAIL .*redemarrages en boucle' "$tmp/out" || fail "la boucle doit etre nommee"
export APP_TEST_READY_MAX=0
asleep; pods_seq "" "$(woken_pod False 0)"; run_rt good; expect "pod pas encore Ready" selfheal BLOCKED 2; deploy "pod pas encore Ready" UNKNOWN
asleep; pods_seq "" "$(woken_pod False 1)"; run_rt good; expect "un seul redemarrage" selfheal BLOCKED 2; deploy "un seul redemarrage" UNKNOWN
asleep; pods_seq "" "$(woken_pod True 2)"; run_rt good; expect "Ready apres deux redemarrages" selfheal BLOCKED 2; deploy "Ready apres deux redemarrages" UNKNOWN
asleep; pods_seq "" "$(woken_pod True 0)"; echo 1 >"$FAKE_DIR/pods-fail-after"; run_rt good; expect "relecture impossible" selfheal BLOCKED 2; deploy "relecture impossible" UNKNOWN
unset APP_TEST_READY_MAX
asleep; pods_seq "" "$(woken_pod True 0)"; cp "$FAKE_DIR/up.json" "$FAKE_DIR/up-late.json"; run_rt good; expect "cible Prometheus en retard" observability PASS 0
rm -f "$FAKE_DIR"/pods-* "$FAKE_DIR/pods.log" "$FAKE_DIR"/up-*
rt_setup; jq --arg t "$(now_minus_h 40)" '.items[0].status.completionTimestamp = $t' "$FAKE_DIR/vb.json" | sponge_to "$FAKE_DIR/vb.json"
run_rt good; expect "backup de 40 h" backup FAIL 1
rt_setup; jq '.data.result[0].value[1] = "0"' "$FAKE_DIR/up.json" | sponge_to "$FAKE_DIR/up.json"; run_rt good
expect "cible up==0" observability FAIL 1
rt_setup; jq '.items[0].status.conditions[0].status = "False"' "$FAKE_DIR/pods.json" | sponge_to "$FAKE_DIR/pods.json"; run_rt good; expect "pod non Ready" selfheal FAIL 1
grep -q '^DEPLOY_HEALTH=FAIL$' "$tmp/out" || fail "pod non Ready: DEPLOY_HEALTH=FAIL absent"
# PLT-398 : pod Evicted/Failed ou en cours de suppression (ancienne revision) ne comptent pas dans DEPLOY_HEALTH
rt_setup; jq --arg a "$A" '.items += [{metadata:{name:($a+"-abc-old"),labels:{app:$a},ownerReferences:[{kind:"ReplicaSet",name:($a+"-abc")}]},status:{phase:"Failed",reason:"Evicted",conditions:[{type:"Ready",status:"False"}],containerStatuses:[{name:$a,restartCount:0}]}}]' "$FAKE_DIR/pods.json" | sponge_to "$FAKE_DIR/pods.json"
run_rt good; expect "pod Evicted ignore" selfheal PASS 0
grep -q '^DEPLOY_HEALTH=PASS$' "$tmp/out" || fail "pod Evicted: DEPLOY_HEALTH doit rester PASS ($(grep '^CHECK selfheal' "$tmp/out"))"
rt_setup; jq --arg a "$A" '.items += [{metadata:{name:($a+"-abc-term"),deletionTimestamp:"2026-01-01T00:00:00Z",labels:{app:$a},ownerReferences:[{kind:"ReplicaSet",name:($a+"-abc")}]},status:{phase:"Running",conditions:[{type:"Ready",status:"False"}],containerStatuses:[{name:$a,restartCount:0}]}}]' "$FAKE_DIR/pods.json" | sponge_to "$FAKE_DIR/pods.json"
run_rt good; expect "pod Terminating ignore" selfheal PASS 0
rt_setup unrestricted; run_rt good; expect "PSA non restricted" network FAIL 1
rt_setup; rm "$FAKE_DIR/ns.json"; run_rt good; expect "namespace absent" selfheal FAIL 1
grep -q '^DEPLOY_HEALTH=UNKNOWN$' "$tmp/out" || fail "aucun pod: DEPLOY_HEALTH doit etre UNKNOWN (pas de revert)"
rt_setup; FAKE_FAIL=1 run_rt good; expect "cluster injoignable" selfheal BLOCKED 2
rt_setup; jq '.items[0].spec.type = "NodePort"' "$FAKE_DIR/svc.json" | sponge_to "$FAKE_DIR/svc.json"; run_rt good; expect "Service NodePort runtime" exposure FAIL 1

# chaos : refuse hors pr-*, delegue a kubectl-rw dans pr-*
rt_setup; run_rt good --chaos
[[ ! -f $FAKE_DIR/rw.log ]] || fail "chaos hors pr-* : aucune suppression permise"
grep -q 'refuse hors namespace pr-' "$tmp/out" || fail "chaos hors pr-*: refus non signale ($(grep '^CHECK selfheal' "$tmp/out"))"
rt_setup; run_rt pr-12-good --chaos
grep -q '^delete pr-12-good pod/good-abc-1' "$FAKE_DIR/rw.log" 2>/dev/null || fail "chaos pr-*: kubectl-rw delete attendu ($(cat "$FAKE_DIR/rw.log" 2>/dev/null))"
grep -q 'chaos: pod good-abc-1 supprime' "$tmp/out" || fail "chaos pr-*: remplacement Ready non constate ($(grep '^CHECK selfheal' "$tmp/out"))"

# --- portee app (namespace partage) et cliquet runtime (PLT-390 correctif) -----------------------
# Les fixtures contiennent une AUTRE app en defaut dans le meme namespace : rien ne doit lui etre impute.
rt_setup; run_rt good
for id in oidc exposure backup observability selfheal; do
  grep -q "^CHECK $id PASS " "$tmp/out" || fail "portee app: $id doit ignorer l'autre app du namespace ($(grep "^CHECK $id " "$tmp/out"))"
done
grep -q 'other' "$tmp/out" && fail "portee app: une ressource de l autre app est citee ($(grep other "$tmp/out" | head -1))"

# namespace non cree par l'app : le label PSA n'est pas impute (PASS informatif)
mk_app shared; rm "$(app shared)/namespace.yaml"; sed -i.bak 's/namespace.yaml, //' "$(app shared)/kustomization.yaml"
A=shared; rt_setup unrestricted; run_rt shared
grep -q '^CHECK network PASS namespace partage' "$tmp/out" || fail "namespace partage: PSA ne doit pas etre impute ($(grep '^CHECK network' "$tmp/out"))"
A=good

# --- PLT-539 (2) : namespace partage, la route d'une AUTRE app n'est pas attribuee a l'app ----------
# L'app "aifam" est deployee dans le namespace partage "media" et rend en plus une route "tv" pour un
# AUTRE namespace ("autrens") : dans "media", la route "tv" appartient a une autre app et ne doit pas
# etre probee au nom de l'app (le controle oidc n'attribue a une app que ses propres routes).
mk_app aifam
rm "$(app aifam)/namespace.yaml"; sed -i.bak 's/namespace.yaml, //' "$(app aifam)/kustomization.yaml"
sed -i.bak 's/namespace: aifam/namespace: media/g' "$(app aifam)"/*.yaml
sed -i.bak 's/includedNamespaces: \[aifam\]/includedNamespaces: [media]/' "$(app aifam)/backup.yaml"
sed -i.bak 's/{ name: external, namespace: gateway }/{ name: internal, namespace: gateway }/' "$(app aifam)/route.yaml"
cat >"$(app aifam)/route-other.yaml" <<K
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: tv, namespace: autrens }
spec:
  parentRefs: [{ name: external, namespace: gateway }]
  hostnames: [tv.example.test]
  rules: [{ backendRefs: [{ name: aifam, port: 80 }] }]
K
sed -i.bak 's#route.yaml,#route.yaml, route-other.yaml,#' "$(app aifam)/kustomization.yaml"
rt_setup_shared() { # rt_setup_shared [gateway de la route propre de l app] : cluster du ns partage "media"
  local gw=${1:-internal}
  echo '{"metadata":{"name":"media","labels":{"pod-security.kubernetes.io/enforce":"restricted"}}}' >"$FAKE_DIR/ns.json"
  jq -n --arg a "$A" '{items:[
    {metadata:{name:($a+"-abc-1"),labels:{app:$a},ownerReferences:[{kind:"ReplicaSet",name:($a+"-abc")}]},status:{phase:"Running",conditions:[{type:"Ready",status:"True"}],containerStatuses:[{name:$a,restartCount:0}]}},
    {metadata:{name:"other-xyz-1",labels:{app:"other"},ownerReferences:[{kind:"ReplicaSet",name:"other-xyz"}]},status:{phase:"Running",conditions:[{type:"Ready",status:"True"}],containerStatuses:[{name:"other",restartCount:0}]}}]}' >"$FAKE_DIR/pods.json"
  jq -n --arg a "$A" '{items:[{metadata:{name:$a},spec:{type:"ClusterIP"}},{metadata:{name:"other-lb"},spec:{type:"NodePort"}}]}' >"$FAKE_DIR/svc.json"
  # la route "tv" d'une AUTRE app sur la gateway external, sans auth : elle ne doit pas etre probee
  jq -n --arg a "$A" --arg gw "$gw" '{items:[{metadata:{name:$a},spec:{parentRefs:[{name:$gw}],hostnames:[($a+".example.test")]}},
    {metadata:{name:"tv"},spec:{parentRefs:[{name:"external"}],hostnames:["tv.example.test"]}}]}' >"$FAKE_DIR/routes.json"
  echo '{"items":[{}]}' >"$FAKE_DIR/pvc.json"; echo '{"items":[]}' >"$FAKE_DIR/cnpg.json"
  jq -n --arg a "$A" --arg t "$(now_minus_h 5)" '{items:[
    {status:{phase:"Completed",completionTimestamp:$t},metadata:{labels:{"velero.io/schedule-name":("daily-"+$a)}},spec:{includedNamespaces:["media"]}}]}' >"$FAKE_DIR/vb.json"
  jq -n --arg a "$A" '{status:"success",data:{result:[{metric:{job:$a,service:$a,pod:($a+"-abc-1")},value:[0,"1"]}]}}' >"$FAKE_DIR/up.json"
  rm -f "$FAKE_DIR/so.json" "$FAKE_DIR/rw.log"
}
A=aifam; rt_setup_shared internal; FAKE_PROBE_HOSTS="tv.example.test" run_rt media
grep -q '^CHECK oidc SKIP ' "$tmp/out" || fail "namespace partage: la route d une autre app ne doit pas etre attribuee ($(grep '^CHECK oidc' "$tmp/out" || echo absent))"
grep -q 'tv.example.test' "$tmp/out" && fail "namespace partage: la route d une autre app a etre probee ($(grep 'tv.example.test' "$tmp/out" | head -1))"
# un vrai defaut reste en FAIL : la PROPRE route externe de l app, sans auth
mk_app aibad
rm "$(app aibad)/namespace.yaml"; sed -i.bak 's/namespace.yaml, //' "$(app aibad)/kustomization.yaml"
sed -i.bak 's/namespace: aibad/namespace: media/g' "$(app aibad)"/*.yaml
sed -i.bak '/OIDC_AUTH_ENABLED/d' "$(app aibad)/app.yaml"
sed -i.bak 's/includedNamespaces: \[aibad\]/includedNamespaces: [media]/' "$(app aibad)/backup.yaml"
A=aibad; rt_setup_shared external; FAKE_PROBE="200 " run_rt media
grep -q '^CHECK oidc FAIL ' "$tmp/out" || fail "vrai defaut oidc: la propre route externe sans auth doit rester FAIL ($(grep '^CHECK oidc' "$tmp/out" || echo absent))"
A=good

# cliquet : violation gelee = PASS baselined ; regression = FAIL ; --no-ratchet montre la dette
mkdir -p "$root/policy"; printf 'good\tselfheal\tFAIL\n' >"$root/policy/app-test-baseline.tsv"
rt_setup; jq '.items[0].status.conditions[0].status = "False"' "$FAKE_DIR/pods.json" | sponge_to "$FAKE_DIR/pods.json"
run_rt good; expect "violation gelee au runtime" selfheal PASS 0
grep -q '^CHECK selfheal PASS baselined' "$tmp/out" || fail "cliquet: mention baselined absente ($(grep '^CHECK selfheal' "$tmp/out"))"
grep -q '^DEPLOY_HEALTH=FAIL$' "$tmp/out" || fail "cliquet: un pod non Ready gele doit rester DEPLOY_HEALTH=FAIL (drill #1688)"
run_rt good --no-ratchet; expect "--no-ratchet" selfheal FAIL 1
rt_setup unrestricted; jq '.items[0].status.conditions[0].status = "False"' "$FAKE_DIR/pods.json" | sponge_to "$FAKE_DIR/pods.json"
jq '.data.result[0].value[1] = "0"' "$FAKE_DIR/up.json" | sponge_to "$FAKE_DIR/up.json"
run_rt good; expect "regression non gelee (observability)" observability FAIL 1
rm -f "$root/policy/app-test-baseline.tsv"

# dossier sans workload (RBAC seul, PLT-392) : selfheal SKIP, pas FAIL "aucun pod"
mk_app bare
cat >"$(app bare)/rbac.yaml" <<K
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: bare, namespace: bare }
rules: []
K
printf 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources: [namespace.yaml, rbac.yaml]\n' >"$(app bare)/kustomization.yaml"
A=bare; rt_setup; run_rt bare
grep -q '^CHECK selfheal SKIP l.app ne declare aucun workload' "$tmp/out" || fail "app sans workload: selfheal doit etre SKIP ($(grep '^CHECK selfheal' "$tmp/out"))"
A=good

if ((fails > 0)); then echo "APP_TEST_CONTRACT=FAIL failures=$fails"; exit 1; fi
echo "APP_TEST_CONTRACT=PASS"
