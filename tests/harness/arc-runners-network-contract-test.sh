#!/usr/bin/env bash
# PLT-1031 : les politiques d'un scale set declarent elles-memes ses acces. Ce test echoue si un scale set perd
# son DNS ou un acces obligatoire, ou recoit un acces prive non declare : adresse IPv4 ou IPv6, entite, pod, avec
# port et protocole (TCP, et UDP pour le DNS). Les selecteurs des politiques rendues sont evalues contre les labels
# des pods runner. Une forme de regle ou une cle de selecteur inconnue est refusee. Non couvert : l'adresse que
# donne un nom DNS admis par toFQDNs. La politique globale clusterwide-dns-kubeapi s'ajoute a celles des scale
# sets (sauf ceux de EXCLUDED, qu'elle ne doit pas selectionner) : ses sorties sont heritees, figees dans INHERITED, et non jugees scale set par scale set. Les namespaces viennent des Applications ARC. Lecture seule, sans cluster.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd); cd "$root"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/check.py" <<'PY'
import copy, glob, ipaddress, re, subprocess, sys, yaml
def render(path):
    out = subprocess.run(["kubectl", "kustomize", path], check=True, capture_output=True, text=True).stdout
    return [d for d in yaml.safe_load_all(out) if d]
SET = "actions.github.com/scale-set-name"
NSLABEL = "io.cilium.k8s.namespace.labels."
clusterwide = [d for d in render("k8s/infrastructure/network/policies/clusterwide")
               if d["kind"] == "CiliumClusterwideNetworkPolicy"]
base = next(d for d in clusterwide if d["metadata"]["name"] == "clusterwide-dns-kubeapi")
sets, pod_labels, ns_labels, policies = {}, {}, {}, []
for d in (d for f in sorted(glob.glob("k8s/optional/github-actions-arc*")) for d in render(f)):
    if d["kind"] == "Application":
        src = d["spec"].get("source") or d["spec"]["sources"][0]
        if "gha-runner-scale-set-controller" in str(src.get("chart", "")) + str(src.get("repoURL", "")):
            continue
        helm = src["helm"]
        values = helm.get("valuesObject") or yaml.safe_load(helm.get("values") or "{}")
        name, ns = values.get("runnerScaleSetName") or helm.get("releaseName") or d["metadata"]["name"], d["spec"]["destination"]["namespace"]
        sets[name] = ns
        # Labels poses par le chart ARC sur un pod runner (releves sur le cluster), plus ceux du template.
        pod_labels[name] = {"io.kubernetes.pod.namespace": ns, SET: name, "actions.github.com/scale-set-namespace": ns,
                            "app.kubernetes.io/name": name, "app.kubernetes.io/instance": name, "app.kubernetes.io/component": "runner",
                            **(((values.get("template") or {}).get("metadata") or {}).get("labels") or {})}
    elif d["kind"] == "Namespace":
        ns_labels[d["metadata"]["name"]] = {NSLABEL + k: v for k, v in (d["metadata"].get("labels") or {}).items()}
    elif d["kind"] in ("CiliumNetworkPolicy", "NetworkPolicy"):
        policies.append(d)
runner_ns = set(sets.values())
# Acces prives admis, chacun lie a un scale set. Une destination nouvelle se justifie ici.
CIDR = {("homelab-infra-ci-arc", "10.0.20.51/32", "8006"), ("homelab-infra-ci-arc", "10.0.20.1/32", "443")}
ENTITY = {("homelab-infra-ci-arc", "host", "8123"), ("homelab-infra-ci-arc", "remote-node", "8123"),
          ("homelab-iac-pilot-arc", "host", "8123"), ("homelab-iac-pilot-arc", "remote-node", "8123"),
          ("kube-ops-ci-arc", "kube-apiserver", "6443")}
APP = {("homelab-infra-ci-arc", "media/polyfin", "80"), ("homelab-iac-pilot-arc", "media/polyfin", "80"),
       ("homelab-iac-pilot-arc", "media/polyfin", "8096"), ("homelab-iac-pilot-arc", "media/aiostreams", "3000")}
APP |= {(s, "agentgateway/agentgateway", "4000") for s, ns in sets.items() if ns == "arc-runners-agent-harness"}
DNS = "kube-system/kube-dns"
EXCLUDED = {"kube-ops-pr-ci-arc", "atlas-ci-arc", "devices-ci-arc", "orilue-ci-arc", "agent-harness-ci-arc", "agent-harness-agents-arc"}  # hors de la politique globale : leur politique propre est toute leur sortie
INHERITED = [  # sorties de clusterwide-dns-kubeapi, communes a tous les scale sets : aucune autre, aucune plus large
    {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}],
     "toPorts": [{"ports": [{"port": "53", "protocol": "UDP"}, {"port": "53", "protocol": "TCP"}],
                  "rules": {"dns": [{"matchPattern": "*"}]}}]},
    {"toEntities": ["kube-apiserver"]}, {"toCIDR": ["10.0.0.0/8"]}]
PRIVATE = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10",
                                             "169.254.0.0/16", "127.0.0.0/8", "fc00::/7", "fe80::/10", "::1/128")]
KINDS = {"toCIDR", "toCIDRSet", "toEntities", "toEndpoints", "toFQDNs", "toPorts"}
REQUIRED = CIDR | ENTITY | APP  # tout acces declare ci-dessus est aussi obligatoire : sans lui, des jobs echouent
def selects(selector, s, unknown):
    """Le selecteur, evalue comme Cilium contre les labels d'un pod runner. Une cle hors modele est refusee."""
    labels = {**pod_labels[s], **ns_labels.get(sets[s], {})}
    exprs = [{"key": k, "operator": "In", "values": [v]} for k, v in (selector.get("matchLabels") or {}).items()]
    unknown |= set(selector) - {"matchLabels", "matchExpressions"}
    result = True
    for e in exprs + (selector.get("matchExpressions") or []):
        key, op = e["key"].removeprefix("k8s:"), e["operator"]
        if key not in labels and not key.startswith((NSLABEL, "reserved:")):
            unknown.add(e["key"])
        if op in ("In", "NotIn"):
            result &= (key in labels and labels[key] in e["values"]) == (op == "In")
        elif op in ("Exists", "DoesNotExist"):
            result &= (key in labels) == (op == "Exists")
        else:
            unknown.add(op)
    return result
def is_public(cidr):
    try:
        net = ipaddress.ip_network(cidr, strict=False)
    except ValueError:  # groupe d'adresses ou valeur inconnue
        return False
    return not any(net.version == n.version and net.overlaps(n) for n in PRIVATE)
def app_id(endpoint):
    """namespace/app quand le selecteur nomme exactement un namespace et une app ; sinon le selecteur, jamais admis."""
    labels = {k.removeprefix("k8s:"): v for k, v in (endpoint.get("matchLabels") or {}).items()}
    ns = labels.pop("io.kubernetes.pod.namespace", None)
    if set(endpoint) == {"matchLabels"} and ns and len(labels) == 1 and set(labels) <= {"app.kubernetes.io/name", "app", "k8s-app"}:
        return f"{ns}/{next(iter(labels.values()))}"
    return f"selector {endpoint}"
def errors(base, policies, clusterwide):
    out = []
    def judged(p, candidates):
        """Scale sets que la politique selectionne ; ce que le test ne sait pas lire est refuse."""
        name, unknown = p["metadata"]["name"], set()
        if p["kind"] == "NetworkPolicy" or "specs" in p:
            out.append(f"{name}: unsupported policy form")
            return []
        selector = (p.get("spec") or {}).get("endpointSelector")
        found = [] if selector is None else [s for s in candidates if selects(selector, s, unknown)]
        out.extend(f"{name}: unsupported selector key {k}" for k in sorted(unknown))
        if found and p["spec"].get("egressDeny"):
            out.append(f"{name}: egressDeny may cut a required access")
        return found
    out_of_base = [p for p in clusterwide if p["metadata"]["name"] != base["metadata"]["name"]]
    inherited = judged(base, sets)  # un refus ou une forme illisible n'est pas admis
    out += [f"{s}: selected by {base['metadata']['name']}" for s in sorted(EXCLUDED) if s not in sets or s in inherited]
    out += [f"{base['metadata']['name']}: egress rule outside INHERITED: {r}"
            for r in base["spec"].get("egress") or [] if r not in INHERITED]
    for p in out_of_base:  # aucune autre politique globale n'ajoute de sortie aux pods des runners
        if judged(p, sets):
            out += [f"{p['metadata']['name']} opens egress from a runner" for r in p["spec"].get("egress") or [] if r]
    dns, seen = set(), set()
    for p in policies:
        if p["metadata"]["namespace"] not in runner_ns:
            continue
        found = judged(p, [s for s, ns in sets.items() if ns == p["metadata"]["namespace"]])
        if not found:
            out.append(f"{p['metadata']['name']}: selects no runner")
        for rule in (p.get("spec") or {}).get("egress") or []:
            entries = [x for tp in rule.get("toPorts") or [] for x in tp.get("ports") or []]
            ports = [str(x["port"]) + ("" if x.get("protocol") == "TCP" else f"/{x.get('protocol', 'ANY')}") for x in entries] or ["*"]
            out += [f"{p['metadata']['name']}: unsupported rule {k}" for k in sorted(set(rule) - KINDS)]
            out += [f"{p['metadata']['name']}: port range {x['port']}-{x['endPort']}" for x in entries if x.get("endPort")]
            # Un motif se termine par deux noms ecrits en entier : ni "*", ni "*.com".
            out += [f"{p['metadata']['name']}: DNS pattern {f['matchPattern']} too wide" for f in rule.get("toFQDNs") or []
                    if "matchPattern" in f and not re.search(r"(^|\.)[a-z0-9-]+\.[a-z0-9-]+$", f["matchPattern"])]
            out += [f"{p['metadata']['name']}: unsupported CIDR set {k}" for c in rule.get("toCIDRSet") or []
                    for k in sorted(set(c) - {"cidr", "cidrGroupRef"})]
            for s in found:
                if any(m.get("matchPattern") == "*" for tp in rule.get("toPorts") or []
                       for m in (tp.get("rules") or {}).get("dns") or []) and "53/UDP" in ports:
                    dns.add(s)
                nets = list(rule.get("toCIDR") or []) + [c.get("cidr", str(c)) for c in rule.get("toCIDRSet") or []]
                private = [c for c in nets if not is_public(c)]
                apps = [app_id(e) for e in rule.get("toEndpoints") or []]
                seen |= {(s, v, port) for v in nets + (rule.get("toEntities") or []) + apps for port in ports}
                for kind, values, allowed in (("cidr", private, CIDR), ("entity", rule.get("toEntities") or [], ENTITY),
                                              ("app", apps, APP | {(s, DNS, "53"), (s, DNS, "53/UDP")})):
                    out += [f"{p['metadata']['name']}: undeclared {kind} {v} port {port} for {s}"
                            for v in values for port in ports if (s, v, port) not in allowed]
                if not any(rule[k] for k in rule if k.startswith("to") and k != "toPorts"):
                    out.append(f"{p['metadata']['name']}: egress rule without destination")
    out += [f"{s}: required access to {v} port {port} missing" for s, v, port in sorted(REQUIRED - seen)]
    out += [f"{s}: no DNS rule with the DNS proxy" for s in sorted(set(sets) - dns)]
    return out
assert len(sets) >= 9 and "homelab-iac-pilot-arc" in sets, sets
if found := errors(base, policies, clusterwide):
    print("\n".join("ARC_RUNNERS_NETWORK=FAIL " + e for e in found)); sys.exit(1)
# Chaque garde doit refuser son contre-exemple.
def mutate(what):
    b, p, c = map(copy.deepcopy, (base, policies, clusterwide))
    return what(b, p, c) or errors(b, p, c)
def extra(name, rule):
    def add(b, p, c): p[-1]["spec"]["egress"].append(rule)
    add.__name__ = name
    return add
def tcp(port, **more): return [{"ports": [{"port": port, "protocol": "TCP", **more}]}]
def pod(**labels): return [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "authentik", **labels}}]
def on(what, name, edit):  # modifie la politique nommee
    def change(b, p, c):
        for x in p:
            if x["metadata"]["name"] == name: edit(x["spec"])
    change.__name__ = what
    return change
def first_port(**more): return lambda spec: spec["egress"][0]["toPorts"][0]["ports"][0].update(more)
PROXMOX = "arc-runners-homelab-infra-proxmox-api"
WIDER = [extra("wide", {"toCIDR": ["10.0.0.0/8"]}), extra("anywhere", {"toPorts": [{"ports": [{"port": "443"}]}]}),
         extra("node", {"toEntities": ["host"]}), on("port range", PROXMOX, first_port(endPort=9000)), on("other protocol", PROXMOX, first_port(protocol="UDP")),
         extra("undeclared app", {"toEndpoints": pod(**{"k8s:app.kubernetes.io/name": "authentik"}), "toPorts": tcp("9000")}),
         extra("whole namespace", {"toEndpoints": pod(), "toPorts": tcp("9000")}),
         extra("every pod", {"toEndpoints": [{}]}),
         extra("DNS server, other port", {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}], "toPorts": tcp("9153")}),
         extra("service", {"toServices": [{"k8sService": {"serviceName": "x", "namespace": "authentik"}}]}),
         extra("private IPv6", {"toCIDR": ["fd00::/8"], "toPorts": tcp("443")}),
         extra("all IPv6", {"toCIDR": ["::/0"], "toPorts": tcp("443")}),
         extra("address group", {"toCIDRSet": [{"cidrGroupRef": "x"}], "toPorts": tcp("443")}),
         extra("any name", {"toFQDNs": [{"matchPattern": "*"}], "toPorts": tcp("443")}),
         extra("any .dev name", {"toFQDNs": [{"matchPattern": "*.dev"}], "toPorts": tcp("443")})]
EMPTY = [extra(f"empty {k}", {k: [], "toPorts": tcp("443")}) for k in sorted(KINDS - {"toPorts"})]
def inherits(b, p, c):
    for e in b["spec"]["endpointSelector"]["matchExpressions"]:
        if e["key"] == "k8s:io.kubernetes.pod.namespace": e["values"].remove("arc-runners-kube-ops-pr")
def no_dns(b, p, c):
    for x in p: x["spec"]["egress"] = [e for e in x["spec"]["egress"] if "53" not in str(e.get("toPorts"))]
def without(name, port):
    return on(f"without {name} {port}", name, lambda spec: spec.update(egress=[e for e in spec["egress"] if f"'{port}'" not in str(e.get("toPorts"))]))
LOST = [without(f"arc-runners-{n}", p) for n, p in (
    ("homelab-iac-pilot-home-assistant", 8123), ("homelab-infra-home-assistant", 8123), ("homelab-infra-proxmox-api", 8006), ("homelab-infra-unifi-api", 443),
    ("homelab-infra-polyfin-api", 80), ("homelab-iac-pilot-egress", 8096), ("homelab-iac-pilot-egress", 3000))]
def any_port(b, p, c):
    for e in (e for x in p for e in x["spec"]["egress"] if "kube-apiserver" in (e.get("toEntities") or [])): e.pop("toPorts", None)
def opened(what, selector):  # politique globale qui ouvre tout
    def add(b, p, c): c.append({"kind": b["kind"], "metadata": {"name": "x"}, "spec": {"endpointSelector": selector, "egress": [{"toEntities": ["all"]}]}})
    add.__name__ = what
    return add
def reselect(what, **selector):  # change les pods vises par une politique requise
    return on(what, PROXMOX, lambda spec: spec["endpointSelector"].update(selector))
def inherited(what, edit):  # elargit la politique globale heritee
    def change(b, p, c): edit(b["spec"]["egress"])
    change.__name__ = what
    return change
BASE = [inherited("inherited new rule", lambda egress: egress.append({"toEntities": ["world"]})),
        inherited("inherited wider rule", lambda egress: egress[-1]["toCIDR"].append("192.168.0.0/16"))]
def globally(what, **spec):
    def add(b, p, c): c.append({"kind": b["kind"], "metadata": {"name": "x"}, **spec})
    add.__name__ = what
    return add
RUNNER, DENY = "homelab-infra-ci-arc", [{"toCIDR": ["10.0.20.51/32"]}]
EVASIONS = [
    reselect("label no runner has", matchLabels={"k8s:app.kubernetes.io/component": "listener", "k8s:" + SET: RUNNER}),
    reselect("unknown label", matchLabels={"k8s:team": "x", "k8s:" + SET: RUNNER}),
    reselect("excluded by expression", matchExpressions=[{"key": "k8s:" + SET, "operator": "NotIn", "values": [RUNNER]}]),
    opened("global by scale set label", {"matchLabels": {"k8s:" + SET: RUNNER}}),
    opened("global by app name", {"matchExpressions": [{"key": "k8s:app.kubernetes.io/name", "operator": "In", "values": [RUNNER]}]}),
    on("deny on a required access", PROXMOX, lambda spec: spec.update(egressDeny=DENY)),
    globally("global deny", spec={"endpointSelector": {}, "egressDeny": DENY}),
    globally("global specs", specs=[{"endpointSelector": {}, "egress": [{"toEntities": ["all"]}]}]),
    extra("carve out", {"toCIDRSet": [{"cidr": "0.0.0.0/0", "except": ["10.0.0.0/8"]}], "toPorts": tcp("443")})]
MUTATIONS = [*BASE, *EVASIONS, inherits, no_dns, any_port, opened("other global", {}), opened("global on runners", {"matchLabels": {"k8s:io.kubernetes.pod.namespace": "arc-runners"}}), *LOST, *WIDER, *EMPTY]
for m in MUTATIONS:
    assert mutate(m), f"self-test: {m.__name__} accepted"
print(f"ARC_RUNNERS_NETWORK=PASS scale_sets={len(sets)} namespaces={len(runner_ns)} mutations={len(MUTATIONS)}")
PY
python3 -I "$tmp/check.py"

# Releve des flux : regroupement, dedoublonnage, et PARTIAL quand le tampon ne couvre pas l'intervalle.
cat >"$tmp/ro" <<'SH'
#!/usr/bin/env bash
if [[ $2 == status ]]; then echo "Current/Max Flows: 4,095/4,095 (100.00%)"; echo "Flows/s: ${FX_RATE:-10.5}"; exit 0; fi
[[ " $* " == *" --to-ip 10.0.0.0/8 "* && " $* " == *" --from-namespace arc-runners-website "* ]] || exit 9
[[ -z ${FX_FAIL:-} ]] || exit 1
f='{"flow":{"uuid":"%s","verdict":"FORWARDED","IP":{"destination":"10.0.20.51"},"l4":{"TCP":{"destination_port":8006}},"source":{"namespace":"arc-runners","labels":["k8s:actions.github.com/scale-set-name=homelab-infra-ci-arc"]},"destination":{"labels":["reserved:world"]},"egress_allowed_by":[{"name":"clusterwide-dns-kubeapi"}]}}\n'
[[ -z ${FX_ICMP:-} ]] || f=${f/'"TCP":{"destination_port":8006}'/'"ICMPv4":{"type":3,"code":3}'}
printf "$f" a; printf "$f" a; printf "$f" b
[[ -z ${FX_LOST:-} ]] || echo '{"lost_events":{"source":"HUBBLE_RING_BUFFER","num_events_lost":"7"}}'
[[ -z ${FX_NODE:-} ]] || echo '{"node_status":{"state_change":"NODE_UNAVAILABLE","node_names":["n1"]}}'
SH
chmod +x "$tmp/ro"; export KUBECTL_RO_SCRIPT="$tmp/ro"
out=$(bash scripts/arc-runner-flows.sh 0 1 2>/dev/null)
grep -qxF "$(printf '2\tarc-runners\thomelab-infra-ci-arc\t10.0.20.51 reserved:world\t8006\tFORWARDED\tclusterwide-dns-kubeapi')" <<<"$out" || { echo "FAIL: flow table"; echo "$out"; exit 1; }
out_icmp=$(FX_ICMP=1 bash scripts/arc-runner-flows.sh 0 1 2>/dev/null)
grep -qxF "$(printf '2\tarc-runners\thomelab-infra-ci-arc\t10.0.20.51 reserved:world\ticmp4/3\tFORWARDED\tclusterwide-dns-kubeapi')" <<<"$out_icmp" || { echo "FAIL: ICMP must be named"; echo "$out_icmp"; exit 1; }
grep -q '^FLOW_SURVEY=COMPLETE reads=1 .*min_buffer_s=390$' <<<"$out" || { echo "FAIL: coverage"; echo "$out"; exit 1; }
rc=0; out=$(FX_FAIL=1 bash scripts/arc-runner-flows.sh 0 1 2>/dev/null) || rc=$?
[[ $rc == 1 && $out == *FLOW_SURVEY=PARTIAL* ]] || { echo "FAIL: a failed read must be PARTIAL"; exit 1; }
for fx in FX_LOST FX_NODE; do # la lecture en boucle ne doit pas jeter les pertes avec les lignes sans flux
  rc=0; out=$(env "$fx=1" bash scripts/arc-runner-flows.sh 0 1 2>/dev/null) || rc=$?
  [[ $rc == 1 && $out == *'FLOW_SURVEY=PARTIAL reads=1 incidents=1 '* ]] || { echo "FAIL: $fx read must be PARTIAL"; echo "$out"; exit 1; }
done
# Lecture continue : meme tableau, duree bornee, PARTIAL si evenements perdus, flux coupe ou noeud indisponible.
mkdir -p "$tmp/hbin"; cat >"$tmp/hbin/hubble" <<SH
#!/usr/bin/env bash
mode=\$(cat "$tmp/mode"); echo "\$*" >>"$tmp/hubble.log"
[[ \$1 == --server && \$2 == 127.0.0.1:4245 && -z \${HUBBLE_SERVER:-} ]] || exit 9
if [[ \$3 == status ]]; then [[ \$mode != down ]]; exit; fi
[[ " \$* " == *" --follow "* && " \$* " == *" --to-ip 10.0.0.0/8 "* && " \$* " == *" --from-namespace arc-runners-website "* ]] || exit 9
"$tmp/ro" hubble observe --from-namespace arc-runners-website --to-ip 10.0.0.0/8 x
case \$mode in
  lost) echo '{"lost_events":{"source":"HUBBLE_RING_BUFFER","num_events_lost":"7"}}' ;;
  node) echo '{"node_status":{"state_change":"NODE_UNAVAILABLE"}}' ;;
  cut) printf '{"flow":{"uuid":"tronq'; touch "$tmp/written"; exit 1 ;;
esac
touch "$tmp/written"; exec /bin/sleep 60
SH
# Horloge fictive : `date` avance d'un pas par appel, `sleep` attend que le faux hubble ait ecrit. Rien ne depend
# de la vitesse de la machine.
cat >"$tmp/hbin/date" <<SH
#!/usr/bin/env bash
step=1; [[ \$(cat "$tmp/mode") != stall ]] || step=40
n=\$((\$(cat "$tmp/clock") + step)); echo "\$n" >"$tmp/clock"; echo "\$n"
SH
cat >"$tmp/hbin/sleep" <<SH
#!/usr/bin/env bash
for ((i = 0; i < 100; i++)); do [[ ! -e "$tmp/written" ]] || break; /bin/sleep 0.1; done
[[ \$(cat "$tmp/mode") != cut ]] || rm -f "$tmp/written"
/bin/sleep 0.3
SH
chmod +x "$tmp/hbin"/*
follow() { # MODE CODE ATTENDU
  echo "$1" >"$tmp/mode"; echo 0 >"$tmp/clock"; rm -f "$tmp/written"; : >"$tmp/hubble.log"; rc=0
  out=$(PATH="$tmp/hbin:$PATH" HUBBLE_SERVER=ailleurs:1 ARC_FLOWS_SECONDS=${SECS:-6} ARC_FLOWS_TICK=1 bash scripts/arc-runner-flows.sh --follow 127.0.0.1:4245 5 2>/dev/null) || rc=$?
  [[ $rc == "$2" && $out == *"$3"* ]] || { echo "FAIL: follow $1 (rc=$rc)"; echo "$out"; exit 1; }
}
follow ok 0 'FLOW_SURVEY=COMPLETE mode=follow flows=3 cuts=0 stalls=0 lost_events=0 node_errors=0'
grep -qxF "$(printf '2\tarc-runners\thomelab-infra-ci-arc\t10.0.20.51 reserved:world\t8006\tFORWARDED\tclusterwide-dns-kubeapi')" <<<"$out" || { echo "FAIL: follow table"; echo "$out"; exit 1; }
[[ $(grep -c -- --follow "$tmp/hubble.log") == 1 ]] || { echo "FAIL: one connection expected"; exit 1; }
follow lost 1 'FLOW_SURVEY=PARTIAL mode=follow flows=3 cuts=0 stalls=0 lost_events=7'
follow node 1 'node_errors=1'
SECS=200 follow stall 1 'cuts=0 stalls='; [[ $out != *stalls=0* ]] || { echo "FAIL: a sleeping host must be PARTIAL"; exit 1; }
follow cut 1 'FLOW_SURVEY=PARTIAL'
[[ $(grep -c -- --follow "$tmp/hubble.log") -ge 2 && $out == *$'\n2\tarc-runners\t'* ]] || { echo "FAIL: a cut stream must resume and keep its flows"; echo "$out"; exit 1; }
follow down 2 ''
for bad in "10.0.0.1:4245 5" "127.0.0.1:4245 0" "127.0.0.1:4245 999" "127.0.0.1 5"; do
  # shellcheck disable=SC2086 # deux arguments
  PATH="$tmp/hbin:$PATH" bash scripts/arc-runner-flows.sh --follow $bad >/dev/null 2>&1 && rc=0 || rc=$?
  [[ $rc == 2 ]] || { echo "FAIL: --follow $bad accepted"; exit 1; }
done
echo "ARC_RUNNER_FLOWS=PASS"
