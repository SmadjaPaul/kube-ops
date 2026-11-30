#!/usr/bin/env bash
# PRD-125 : preuve des flux Music Assistant -> enceintes du VLAN Media (Chromecast /
# Android TV) sur les ports de controle Cast (8008, 8009, 8443). Le script est exerce
# avec un `kubectl-ro.sh` injecte (KUBECTL_RO_SCRIPT) : aucun cluster, aucun reseau,
# aucun jeton. Le contrat statique verifie que la politique Cilium admet les
# enceintes Chromecast declarees dans desired.json sur ces ports (mktemp, aucune
# ecriture dans le depot, aucun port fixe).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/ma-speaker-flow-proof.sh"
app_dir="$repo_root/k8s/applications/automation/music-assistant"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/ma-speaker-flow-proof.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "MA_SPEAKER_FLOW_PROOF_TEST=FAIL $*" >&2
  exit 1
}

# assertions : code de retour attendu, check attendu, verdict global attendu
expect_rc() { [ "$RC" -eq "$1" ] || fail "$2 : rc attendu $1, obtenu $RC"; }
expect_check() { grep -q "^CHECK ma-speaker-$1 $2" "$tmp/out" || fail "check $1 $2 absent: $(cat "$tmp/out")"; }
expect_verdict() { grep -q "^MA_SPEAKER_PROOF=$1$" "$tmp/out" || fail "verdict $1 absent: $(cat "$tmp/out")"; }

[ -f "$script" ] || fail "script absent: scripts/ma-speaker-flow-proof.sh"

# --- faux kubectl-ro.sh : repond a `hubble observe`, rien d'autre --------------------
cat >"$tmp/kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"${FAKE_LOG:?}"
case "$1 $2" in
  "hubble observe") ;;
  *) exit 9 ;;
esac
# Le CLI reel sort un document JSON par flux (`{"flow":{...}}`) et rien sur stdout
# quand aucun flux ne correspond ; sans `--output json` il sort en `compact` (texte).
case "$*" in
  *"--output json"*) ;;
  *) exit 2 ;;
esac
fwd='{"flow":{"verdict":"FORWARDED","source":{"ip":"10.42.3.7","namespace":"music-assistant"},"destination":{"ip":"10.0.35.241","port":"8009"},"node_name":"talos-worker-1"}}'
drop='{"flow":{"verdict":"DROPPED","source":{"ip":"10.42.3.7","namespace":"music-assistant"},"destination":{"ip":"10.0.35.241","port":"8443"},"drop_reason":"POLICY_DENIED"}}'
case "${FAKE_SCENARIO:?}" in
  pass) [[ "$*" == *"--verdict DROPPED"* ]] || echo "$fwd" ;;
  drop) [[ "$*" == *"--verdict DROPPED"* ]] && echo "$drop" || : ;;
  empty) ;;
  multi) case "$*" in *DROPPED*) echo "$drop"; echo "$drop" ;; *FORWARDED*) echo "$fwd" ;; *) echo "$drop"; echo "$fwd" ;; esac ;;
  broken) exit 2 ;;
  compact) echo "music-assistant/ma-abc 41234 -> 10.0.35.241 8009 ipv4 ALLOWED (TCP Flags: SYN)" ;;
  *) exit 9 ;;
esac
SH
chmod +x "$tmp/kubectl-ro.sh"

RC=0
run() { # <scenario> [args...] : remplit $tmp/out et RC
  local scen=$1
  shift
  : >"$tmp/ro.log"
  set +e
  FAKE_SCENARIO="$scen" FAKE_LOG="$tmp/ro.log" KUBECTL_RO_SCRIPT="$tmp/kubectl-ro.sh" \
    bash "$script" "$@" >"$tmp/out" 2>"$tmp/err"
  RC=$?
  set -e
}

# --- 1. Scenario nominal : flux FORWARDED, aucun drop, retour present ----------------
run pass
expect_rc 0 "scenario nominal"
for c in policy control drops return; do expect_check "$c" PASS; done
grep -q '8009' "$tmp/out" || fail "port Cast absent de la raison: $(cat "$tmp/out")"
expect_verdict PASS

# --- 2. Flux DROPPED : la politique refuse, preuve FAIL ------------------------------
run drop
expect_rc 1 "flux refuse"
expect_check drops FAIL
expect_check control FAIL
expect_verdict FAIL

# --- 3. Aucun flux observe : BLOCKED, pas FAIL (absence de preuve != defaut) ---------
run empty
expect_rc 2 "aucun flux"
expect_check control BLOCKED
expect_verdict BLOCKED

# --- 4. Acces Hubble refuse : BLOCKED avec la raison ---------------------------------
run broken
expect_rc 2 "acces refuse"
expect_verdict BLOCKED
grep -qi 'acces' "$tmp/out" || fail "raison d'acces absente: $(cat "$tmp/out")"

# --- 5. Sortie compact (CLI sans --output json) : BLOCKED, jamais « 0 flux DROPPED » -
# Le CLI sort en compact par defaut : la sortie n'est pas du JSON. Le script doit
# alors rester BLOCKED, sans annoncer « 0 flux DROPPED » (absence de preuve n'est
# pas une absence de refus) et sans avorter sur une erreur bash.
run compact
expect_rc 2 "sortie compact"
expect_verdict BLOCKED
for c in control drops return; do expect_check "$c" BLOCKED; done
if grep -q 'ma-speaker-drops PASS' "$tmp/out"; then
  fail "sortie compact annoncee sans refus: $(cat "$tmp/out")"
fi

# --- 6. Lecture seule : que des flux Hubble, vers l'enceinte declaree dans Git -------
run pass
grep -qv '^hubble observe' "$tmp/ro.log" && fail "appel non observe: $(cat "$tmp/ro.log")"
grep -q -- '--to-ip 10.0.35.241' "$tmp/ro.log" || fail "enceinte Chromecast non interrogee"
grep -q -- '--verdict FORWARDED' "$tmp/ro.log" || fail "verdict FORWARDED jamais demande"
grep -q -- '--verdict DROPPED' "$tmp/ro.log" || fail "verdict DROPPED jamais demande"
# Le CLI ne sort du JSON que sur demande explicite : sans ce flag la sortie est
# compact et illisible.
grep -q -- '--output json' "$tmp/ro.log" || fail "sortie JSON jamais demandee: $(cat "$tmp/ro.log")"

# --- 7. Usage invalide refuse avant tout appel ---------------------------------------
run pass --bogus
expect_rc 2 "usage invalide"
[ ! -s "$tmp/ro.log" ] || fail "usage invalide a atteint kubectl-ro"

# --- 8. Contrat statique : la politique admet les enceintes Chromecast sur les ports Cast
yq -o=json -I=0 '.spec.egress' "$app_dir/networkpolicy.yaml" >"$tmp/egress.json"
python3 -I - "$tmp/egress.json" "$app_dir/reconcile/desired.json" <<'PY' || fail "la politique n'admet pas les enceintes Chromecast sur 8008/8009/8443"
import ipaddress, json, sys
rules = json.load(open(sys.argv[1]))
desired = json.load(open(sys.argv[2]))
speakers = [ip for p in desired["providers"] if p["domain"] == "chromecast"
            for ip in p["values"]["manual_discovery_ip_addresses"]]
needed = {"8008", "8009", "8443"}
if not speakers:
    sys.exit("aucune enceinte Chromecast declaree")
for ip in speakers:
    admitted = {str(port["port"]) for rule in rules if "toCIDR" in rule
                and any(ipaddress.ip_address(ip) in ipaddress.ip_network(c) for c in rule["toCIDR"])
                for tp in rule.get("toPorts", []) for port in tp.get("ports", [])}
    if needed - admitted:
        sys.exit(f"{ip} : ports non admis {sorted(needed - admitted)}")
print(f"policy : {len(speakers)} enceinte(s) Chromecast admises sur {sorted(needed)}")
PY

# --- 9. Plusieurs documents : les compteurs agregent tous les flux -------------------
run multi  # requete de retour : DROP puis FORWARDED, le verdict ne depend pas du 1er flux
expect_rc 1 "deux flux refuses"
grep -q 'ma-speaker-drops FAIL 2 flux DROPPED' "$tmp/out" && grep -q 'ma-speaker-return PASS' "$tmp/out" || fail "compteurs faux: $(cat "$tmp/out")"

echo "MA_SPEAKER_FLOW_PROOF_TEST=PASS scenarios pass/drop/empty/multi/refus/compact ; ports Cast admis par la politique"
