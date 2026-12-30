#!/usr/bin/env bash
# Contrat : le syslog UniFi (UDP 1514) vers Alloy.
#
# Constat (Hubble, 30/12) : les paquets d'UniFi (10.0.20.1) arrivaient et Cilium les
# refusait (policy-verdict:none). Un `ingressDeny` ne vaut jamais autorisation.
#
# Contrat verifie sur k8s/infrastructure/monitoring/alloy/unifi-syslog-networkpolicy.yaml :
#   - une regle `ingress` admet 10.0.20.1/32 sur UDP 1514, et elle seule ;
#   - aucune autre source ni aucun autre port n'est admis par cette politique ;
#   - `ingressDeny` seul est refuse.
# Statique, aucun acces cluster. Les cas negatifs (copies cassees) doivent etre refuses.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
policy="$repo_root/k8s/infrastructure/monitoring/alloy/unifi-syslog-networkpolicy.yaml"

command -v yq >/dev/null 2>&1 || { echo 'ALLOY_UNIFI_SYSLOG_INGRESS=BLOCKED missing_tool=yq' >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo 'ALLOY_UNIFI_SYSLOG_INGRESS=BLOCKED missing_tool=jq' >&2; exit 2; }

work="$(mktemp -d "${TMPDIR:-/tmp}/alloy-unifi-syslog-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

contract_ok() { # <fichier yaml>
  yq -o=json -I=0 '.' "$1" | jq -e '
    .kind == "CiliumNetworkPolicy"
    and (.spec.ingress | type) == "array"
    and (.spec.ingress | length) == 1
    and (.spec.ingress[0] | keys) == ["fromCIDR", "toPorts"]
    and .spec.ingress[0].fromCIDR == ["10.0.20.1/32"]
    and (.spec.ingress[0].toPorts | length) == 1
    and .spec.ingress[0].toPorts[0].ports == [{"port": "1514", "protocol": "UDP"}]
  ' >/dev/null 2>&1
}

contract_ok "$policy" ||
  { echo 'ALLOY_UNIFI_SYSLOG_INGRESS=FAIL la politique n admet pas exactement 10.0.20.1/32 sur UDP 1514' >&2; exit 1; }

write_fixture() { # <nom> : le corps de spec arrive sur l'entree standard
  {
    printf '%s\n' 'apiVersion: cilium.io/v2' 'kind: CiliumNetworkPolicy' 'metadata:' \
      '  name: alloy-unifi-syslog-ingress' '  namespace: monitoring' 'spec:' \
      '  endpointSelector:' '    matchLabels:' '      app.kubernetes.io/name: alloy'
    cat
  } >"$work/$1.yaml"
}

write_fixture bad-deny-only <<'YAML'
  ingressDeny:
    - fromCIDRSet:
        - cidr: 0.0.0.0/0
          except:
            - 10.0.20.1/32
      toPorts:
        - ports:
            - port: "1514"
              protocol: UDP
YAML

write_fixture bad-world <<'YAML'
  ingress:
    - fromCIDR:
        - 0.0.0.0/0
      toPorts:
        - ports:
            - port: "1514"
              protocol: UDP
YAML

write_fixture bad-subnet <<'YAML'
  ingress:
    - fromCIDR:
        - 10.0.20.0/24
      toPorts:
        - ports:
            - port: "1514"
              protocol: UDP
YAML

write_fixture bad-extra-port <<'YAML'
  ingress:
    - fromCIDR:
        - 10.0.20.1/32
      toPorts:
        - ports:
            - port: "1514"
              protocol: UDP
            - port: "4318"
              protocol: TCP
YAML

write_fixture bad-tcp <<'YAML'
  ingress:
    - fromCIDR:
        - 10.0.20.1/32
      toPorts:
        - ports:
            - port: "1514"
              protocol: TCP
YAML

write_fixture bad-extra-source <<'YAML'
  ingress:
    - fromCIDR:
        - 10.0.20.1/32
        - 10.0.10.0/24
      toPorts:
        - ports:
            - port: "1514"
              protocol: UDP
YAML

for fixture in bad-deny-only bad-world bad-subnet bad-extra-port bad-tcp bad-extra-source; do
  if contract_ok "$work/$fixture.yaml"; then
    echo "ALLOY_UNIFI_SYSLOG_INGRESS=FAIL self-test: la variante cassee $fixture a ete acceptee" >&2
    exit 1
  fi
done

echo 'ALLOY_UNIFI_SYSLOG_INGRESS=PASS'
