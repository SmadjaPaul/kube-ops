#!/usr/bin/env bash
# PRD-125 : preuve des flux Music Assistant -> enceintes du VLAN Media
# (Chromecast / Android TV) sur les ports de controle Cast (8008, 8009, 8443).
# `scripts/ma-speaker-flow-proof.sh` est exerce avec un `kubectl-ro.sh` injecte
# (KUBECTL_RO_SCRIPT) : aucun cluster, aucun reseau, aucun jeton. Le contrat
# statique verifie que la politique Cilium admet les enceintes Chromecast
# declarees dans desired.json sur ces ports (le script ne peut pas prouver un
# flux que l'etat voulu n'admet pas).
# Statique : mktemp, aucune ecriture dans le depot, aucun port fixe.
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

[ -f "$script" ] || fail "script absent: scripts/ma-speaker-flow-proof.sh"

# --- faux kubectl-ro.sh : repond a `hubble observe`, rien d'autre --------------------
cat >"$tmp/kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"${FAKE_LOG:?}"
case "$1 $2" in
  "hubble observe") ;;
  *) exit 9 ;;
esac
fwd='{"flows":[{"verdict":"FORWARDED","source":{"ip":"10.42.3.7","namespace":"music-assistant"},"destination":{"ip":"10.0.35.241","port":"8009"},"node_name":"talos-worker-1"}]}'
drop='{"flows":[{"verdict":"DROPPED","source":{"ip":"10.42.3.7","namespace":"music-assistant"},"destination":{"ip":"10.0.35.241","port":"8443"},"drop_reason":"POLICY_DENIED"}]}'
case "${FAKE_SCENARIO:?}" in
  pass)
    if [[ "$*" == *"--verdict DROPPED"* ]]; then echo '{"flows":[]}'; else echo "$fwd"; fi ;;
  drop)
    if [[ "$*" == *"--verdict DROPPED"* ]]; then echo "$drop"; else echo '{"flows":[]}'; fi ;;
  empty) echo '{"flows":[]}' ;;
  broken) exit 2 ;;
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
[ "$RC" -eq 0 ] || fail "attendu rc=0, obtenu rc=$RC ($(cat "$tmp/err"))"
for c in policy control drops return; do
  grep -q "^CHECK ma-speaker-$c PASS" "$tmp/out" || fail "$c non passe: $(cat "$tmp/out")"
done
grep -q '8009' "$tmp/out" || fail "port Cast absent de la raison: $(cat "$tmp/out")"
grep -q '^MA_SPEAKER_PROOF=PASS$' "$tmp/out" || fail "verdict final absent: $(cat "$tmp/out")"

# --- 2. Flux DROPPED : la politique refuse, preuve FAIL ------------------------------
run drop
[ "$RC" -eq 1 ] || fail "attendu rc=1 sur un drop, obtenu rc=$RC"
for c in drops control; do
  grep -q "^CHECK ma-speaker-$c FAIL" "$tmp/out" || fail "$c non en echec: $(cat "$tmp/out")"
done
grep -q '^MA_SPEAKER_PROOF=FAIL$' "$tmp/out" || fail "verdict final absent: $(cat "$tmp/out")"

# --- 3. Aucun flux observe : BLOCKED, pas FAIL (absence de preuve != defaut) ---------
run empty
[ "$RC" -eq 2 ] || fail "attendu rc=2 sans flux, obtenu rc=$RC"
grep -q '^CHECK ma-speaker-control BLOCKED' "$tmp/out" || fail "controle non bloque: $(cat "$tmp/out")"
grep -q '^MA_SPEAKER_PROOF=BLOCKED$' "$tmp/out" || fail "verdict final absent: $(cat "$tmp/out")"

# --- 4. Acces Hubble refuse : BLOCKED avec la raison ---------------------------------
run broken
[ "$RC" -eq 2 ] || fail "attendu rc=2 sur un acces refuse, obtenu rc=$RC"
grep -q '^MA_SPEAKER_PROOF=BLOCKED$' "$tmp/out" || fail "verdict final absent: $(cat "$tmp/out")"
grep -qi 'acces' "$tmp/out" || fail "raison d'acces absente: $(cat "$tmp/out")"

# --- 5. Lecture seule : que des flux Hubble, vers l'enceinte declaree dans Git -------
run pass
grep -qv '^hubble observe' "$tmp/ro.log" && fail "appel non observe: $(cat "$tmp/ro.log")"
grep -q -- '--to-ip 10.0.35.241' "$tmp/ro.log" || fail "enceinte Chromecast non interrogee: $(cat "$tmp/ro.log")"
grep -q -- '--verdict FORWARDED' "$tmp/ro.log" || fail "verdict FORWARDED jamais demande"
grep -q -- '--verdict DROPPED' "$tmp/ro.log" || fail "verdict DROPPED jamais demande"

# --- 6. Usage invalide refuse avant tout appel ---------------------------------------
: >"$tmp/ro.log"
run pass --bogus
[ "$RC" -eq 2 ] || fail "usage invalide accepte (rc=$RC)"
[ ! -s "$tmp/ro.log" ] || fail "usage invalide a atteint kubectl-ro"

# --- 7. Contrat statique : la politique admet les enceintes Chromecast sur les ports Cast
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
    admitted = {str(port["port"])
                for rule in rules if "toCIDR" in rule
                and any(ipaddress.ip_address(ip) in ipaddress.ip_network(c) for c in rule["toCIDR"])
                for to_ports in rule.get("toPorts", []) for port in to_ports.get("ports", [])}
    if needed - admitted:
        sys.exit(f"{ip} : ports non admis {sorted(needed - admitted)}")
print(f"policy : {len(speakers)} enceinte(s) Chromecast admises sur {sorted(needed)}")
PY

echo "MA_SPEAKER_FLOW_PROOF_TEST=PASS scenarios pass/drop/empty/refus ; ports Cast admis par la politique"
