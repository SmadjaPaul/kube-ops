#!/usr/bin/env bash
# Contrat de l'espace Fichiers (OpenCloud) : routes, comptes, quotas, volume gardé, sauvegarde cohérente.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
r="$tmp/r.yaml"
kustomize build "$repo/k8s/optional/opencloud" >"$r"
bp="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-opencloud.yaml"

eq() { # libellé, attendu, obtenu
  if [ "$2" != "$3" ]; then echo "FAIL $1: attendu [$2], obtenu [$3]" >&2; exit 1; fi
}
q() { yq -N -r "$1" "${2:-$r}" | sort -u | paste -sd' ' -; }
j() { yq -N -o=json -I=0 "$1" "${2:-$r}"; }

eq 'un seul namespace' opencloud "$(q 'select(.kind != "Namespace") | .metadata.namespace')"
eq 'aucun Secret dans Git' '' "$(q 'select(.kind == "Secret") | .metadata.name')"
eq 'images sans digest' '' "$(q '.. | select(has("image")) | .image | select(test("@sha256:[0-9a-f]{64}$") | not)')"
eq 'PSA' restricted "$(q 'select(.kind == "Namespace") | .metadata.labels | to_entries[] | select(.key | test("^pod-security")) | .value')"
# La route Internet a son Application : la synchro d'`opencloud` ne peut pas l'ouvrir.
eq 'routes' 'opencloud=internal:fichiers.smadja.dev' \
  "$(q 'select(.kind == "HTTPRoute") | .metadata.name + "=" + ([.spec.parentRefs[].name] | join(",")) + ":" + ([.spec.hostnames[]] | join(","))')"
x="$tmp/x.yaml"; ax="$repo/k8s/bootstrap/argocd-root/opencloud-acces-exterieur-application.yaml"
kustomize build "$repo/k8s/optional/opencloud-acces-exterieur" >"$x"
eq 'accès extérieur seul' 'HTTPRoute/opencloud-external Service/opencloud-deny' "$(q '.kind + "/" + .metadata.name' "$x")"
eq 'route Internet' external:fichiers.smadja.dev "$(q 'select(.kind == "HTTPRoute") | .spec.parentRefs[].name + ":" + .spec.hostnames[]' "$x")"
eq 'accès extérieur à part' 'false k8s/optional/opencloud-acces-exterieur' "$(q '(.spec.syncPolicy | has("automated") | tostring) + " " + .spec.source.path' "$ax")"
ext='select(.kind == "HTTPRoute") | .spec.rules'
eq 'refus sans pod' false "$(q 'select(.kind == "Service" and .metadata.name == "opencloud-deny") | .spec | has("selector")' "$x")"
j "$ext" "$x" >"$tmp/regles.json"
python3 -I - "$tmp/regles.json" <<'PY'
"""Choix de la règle comme Cilium 1.20 : expression de chemin la plus longue, préfixe le plus long, nombre d'en-têtes.
Envoy compare le chemin brut entier, et les en-têtes répétés joints par une virgule."""
import json, re, sys

regles = json.load(open(sys.argv[1]))
assert len(regles) <= 16 and all(len(r["matches"]) <= 64 for r in regles), "limites de HTTPRoute"
choix = []
for r in regles:
    (sortie,) = r["backendRefs"]
    assert sortie["port"] == 80
    retire = [h.lower() for f in r.get("filters", []) for h in f["requestHeaderModifier"]["remove"]]
    for m in r["matches"]:
        (entete,) = m.get("headers") or [None]
        assert entete is None or (entete["name"], entete["type"]) == ("Authorization", "RegularExpression")
        expr = m["path"]["type"] == "RegularExpression"
        assert expr or m["path"]["type"] == "PathPrefix"
        choix.append((expr, m["path"]["value"], entete and entete["value"], sortie["name"], "authorization" in retire))
choix.sort(key=lambda c: (-len(c[1]) if c[0] else 0, -len(c[1]), c[2] is None))


def route(chemin, *autorisations):
    for expr, valeur, entete, sortie, retire in choix:
        ok = re.fullmatch(valeur, chemin) if expr else valeur == "/" or chemin == valeur or chemin.startswith(valeur + "/")
        if ok and (entete is None or autorisations and re.fullmatch(entete, ",".join(autorisations))):
            return "refus" if sortie == "opencloud-deny" else "sans" if retire else "avec"


jeton, base = "Bearer eyJhbGciOi.eyJzdWIi-_.c2ln", "Basic eDp4"
cas = [
    *(("refus", c, *a) for a in ((), (jeton,)) for c in (
        "/auth-app", "/auth-app/tokens", "//auth-app/tokens", "///auth-app//tokens", "//graph/v1.0/me")),
    *(("refus", "/graph/v1.0/me", *a) for a in ((base,), ("basic eDp4",), ("BASIC eDp4",), (base, jeton), (jeton, base), (base, base))),
    # Web, bureau et mobile ; envoi tus et adresse signée ne portent pas toujours l'en-tête.
    *(("avec", c, jeton) for c in ("/graph/v1.0/me", "/remote.php/dav/spaces/a$b!c/d%20e", "/data/simple", "/ocs/v2.php/cloud/user")),
    *(("sans", c) for c in ("/", "/status.php", "/oidc-callback.html", "/remote.php/dav/spaces/a", "/data/tus/eyJ.a.b", "/auth-apps")),
    *(("sans", "/graph/v1.0/me", *a) for a in (("Digest x",), ("Bearer",), ("Bearer a", "Bearer b"), ("Bearer a b",), ("Negotiate x", jeton))),
]
for attendu, *demande in cas:
    assert route(*demande) == attendu, f"{demande}: attendu {attendu}, obtenu {route(*demande)}"
PY
eq 'synchro manuelle' false "$(q '.spec.syncPolicy | has("automated")' "$repo/k8s/bootstrap/argocd-root/opencloud-application.yaml")"

# Volume : gardé par Argo et par sa classe, copié par Longhorn hors site au début, jamais par Velero.
pvc='select(.kind == "PersistentVolumeClaim")'
eq 'classe du volume' longhorn-bulk "$(q "$pvc | .spec.storageClassName")"
eq 'volume jamais retiré' 'Prune=false,Delete=false' "$(q "$pvc | .metadata.annotations[\"argocd.argoproj.io/sync-options\"]")"
eq 'namespace jamais retiré' 'Prune=false,Delete=false' "$(q 'select(.kind == "Namespace") | .metadata.annotations["argocd.argoproj.io/sync-options"]')"
eq 'copie Longhorn du début' '{"recurring-job-group.longhorn.io/default":"enabled","recurring-job-group.longhorn.io/offsite":"enabled","recurring-job.longhorn.io/source":"enabled"}' "$(j "$pvc | .metadata.labels")"
dep='select(.kind == "Deployment")'
eq 'Velero écarté' data,tmp,config "$(q "$dep | .spec.template.metadata.annotations[\"backup.velero.io/backup-volumes-excludes\"]")"
# La sauvegarde pilote `replicas` : déclaré dans Git, Argo relancerait le pod pendant la copie.
eq 'replicas hors de Git' false "$(q "$dep | .spec | has(\"replicas\")")"
eq 'arrêt avant remplacement' Recreate "$(q "$dep | .spec.strategy.type")"
eq 'une version du serveur' 1 "$(yq ea -N -r "$dep | .spec.template.spec | (.initContainers + .containers)[].image" "$r" | sort -u | wc -l | tr -d ' ')"

env_of() { q "$dep | .spec.template.spec.containers[] | .env[] | select(.name == \"$1\") | .value"; }
while IFS='=' read -r nom valeur; do eq "$nom" "$valeur" "$(env_of "$nom")"; done <<'V'
OC_URL=https://fichiers.smadja.dev
OC_DEFAULT_LANGUAGE=fr
OC_INSECURE=false
OC_OIDC_ISSUER=https://auth.smadja.dev/application/o/opencloud/
OC_OIDC_CLIENT_ID=opencloud
PROXY_OIDC_AUDIENCES=opencloud
PROXY_AUTOPROVISION_CLAIM_USERNAME=sub
PROXY_USER_OIDC_CLAIM=sub
PROXY_USER_CS3_CLAIM=username
PROXY_AUTOPROVISION_ACCOUNTS=true
GRAPH_USERNAME_MATCH=none
PROXY_ENABLE_BASIC_AUTH=false
PROXY_ENABLE_APP_AUTH=true
OC_EXCLUDE_RUN_SERVICES=idp
GRAPH_ASSIGN_DEFAULT_USER_ROLE=false
OC_SPACES_MAX_QUOTA=150000000000
OC_SHARING_PUBLIC_SHARE_MUST_HAVE_PASSWORD=true
OC_SHARING_PUBLIC_WRITEABLE_SHARE_MUST_HAVE_PASSWORD=true
WEBFINGER_DESKTOP_OIDC_CLIENT_SCOPES=openid,profile,email,groups,offline_access
WEBFINGER_ANDROID_OIDC_CLIENT_SCOPES=openid,profile,email,groups,offline_access
WEBFINGER_IOS_OIDC_CLIENT_SCOPES=openid,profile,email,groups,offline_access
V
proxy="$repo/k8s/optional/opencloud/proxy.yaml"
# Les trois rôles qui ont un espace personnel, par identifiant amont ; 150 Go chacun.
eq 'quota par personne' '{"71881883-1768-46bd-a24d-a356a2afdf7f":150000000000,"2aadd357-682c-406b-8874-293091995fdd":150000000000,"d7beeea8-8ff4-406b-8fb6-ab2dd81e6b11":150000000000}' "$(j '.role_quotas' "$proxy")"
eq 'rôles' 'admin=authentik-admins user=family user=professional' "$(q '.role_assignment.oidc_role_mapper.role_mapping[] | .role_name + "=" + .claim_value' "$proxy")"

# Réseau : tout est fermé par défaut ; le serveur ne parle ni à l'API Kubernetes ni au réseau interne.
cnp() { printf 'select(.kind == "CiliumNetworkPolicy" and .metadata.name == "%s") | .spec' "$1"; }
eq 'fermeture par défaut' '{"egress":[{}],"enableDefaultDeny":{"egress":true,"ingress":true},"endpointSelector":{},"ingress":[{}]}' "$(j "$(cnp default-deny)")"
eq 'entrée du serveur' '[{"fromEntities":["ingress"],"toPorts":[{"ports":[{"port":"8080","protocol":"TCP"}]}]},{"fromEndpoints":[{"matchLabels":{"app":"mcp-gateway","k8s:io.kubernetes.pod.namespace":"mcp-gateway"}}],"toPorts":[{"ports":[{"port":"8080","protocol":"TCP"}]}]}]' "$(j "$(cnp opencloud) | .ingress")"
eq 'sorties du serveur' '[{"toEndpoints":[{"matchLabels":{"k8s:io.kubernetes.pod.namespace":"kube-system","k8s:k8s-app":"kube-dns"}}],"toPorts":[{"ports":[{"port":"53","protocol":"UDP"},{"port":"53","protocol":"TCP"}],"rules":{"dns":[{"matchName":"auth.smadja.dev"}]}}]},{"toCIDRSet":[{"cidr":"10.0.20.192/32"}],"toPorts":[{"ports":[{"port":"443","protocol":"TCP"}]}]},{"toEndpoints":[{"matchLabels":{"app.kubernetes.io/name":"authentik","k8s:io.kubernetes.pod.namespace":"auth"}}],"toPorts":[{"ports":[{"port":"9000","protocol":"TCP"}]}]},{"toFQDNs":[{"matchName":"auth.smadja.dev"}],"toPorts":[{"ports":[{"port":"443","protocol":"TCP"}]}]}]' "$(j "$(cnp opencloud) | .egress")"
eq 'sorties refusées au serveur' '[{"toEntities":["kube-apiserver"]},{"toCIDRSet":[{"cidr":"10.0.0.0/8","except":["10.0.20.192/32"]}]}]' "$(j "$(cnp opencloud) | .egressDeny")"
eq 'API pour la seule sauvegarde' '{"egress":[{"toEntities":["kube-apiserver"]}],"endpointSelector":{"matchLabels":{"app.kubernetes.io/component":"sauvegarde","app.kubernetes.io/name":"restic-backup"}}}' "$(j "$(cnp opencloud-restic-api)")"

eq 'sorties de la sauvegarde' '[{"toEndpoints":[{"matchLabels":{"k8s:io.kubernetes.pod.namespace":"kube-system","k8s:k8s-app":"kube-dns"}}],"toPorts":[{"ports":[{"port":"53","protocol":"UDP"},{"port":"53","protocol":"TCP"}],"rules":{"dns":[{"matchPattern":"*.eu.r2.cloudflarestorage.com"},{"matchName":"kubernetes.default.svc.cluster.local"}]}}]},{"toFQDNs":[{"matchPattern":"*.eu.r2.cloudflarestorage.com"}],"toPorts":[{"ports":[{"port":"443","protocol":"TCP"}]}]}]' "$(j "$(cnp opencloud-restic) | .egress")"
eq 'politiques' 'default-deny opencloud opencloud-restic opencloud-restic-api' "$(q 'select(.kind == "CiliumNetworkPolicy" or .kind == "NetworkPolicy") | .metadata.name')"

# Alertes : service arrêté, volume presque plein.
regle() { j "select(.kind == \"PrometheusRule\") | .spec.groups[].rules[] | select(.alert == \"$1\") | [.expr, .for, .labels.severity]" | sed "/^\[\]$/d"; }
eq 'alerte arrêt' '["kube_deployment_status_replicas_ready{namespace=\"opencloud\", deployment=\"opencloud\"} < 1","90m","critical"]' "$(regle OpencloudArrete)"
eq 'alerte volume' '["1 - kubelet_volume_stats_available_bytes{namespace=\"opencloud\", persistentvolumeclaim=\"opencloud-data\"}\n  / kubelet_volume_stats_capacity_bytes{namespace=\"opencloud\", persistentvolumeclaim=\"opencloud-data\"} > 0.7","1h","warning"]' "$(regle OpencloudVolumeRemplissage)"

# Droits de la sauvegarde : ce Deployment seulement.
eq 'droits' '[{"apiGroups":["apps"],"resourceNames":["opencloud"],"resources":["deployments/scale"],"verbs":["get","patch"]},{"apiGroups":["apps"],"resourceNames":["opencloud"],"resources":["deployments"],"verbs":["get"]},{"apiGroups":[""],"resources":["pods"],"verbs":["list"]}]' "$(j 'select(.kind == "Role") | .rules')"
cj() { printf 'select(.kind == "CronJob" and .metadata.name == "%s") | .spec' "$1"; }
pod='.jobTemplate.spec.template.spec'
eq 'jeton Kubernetes' 'opencloud-restauration=false opencloud-restic-backup=true opencloud-restic-maintenance=false' \
  "$(q 'select(.kind == "CronJob") | .metadata.name + "=" + (.spec.jobTemplate.spec.template.spec.automountServiceAccountToken | tostring)')"
eq 'sauvegarde active' 'opencloud-restauration=true opencloud-restic-backup=false opencloud-restic-maintenance=false' \
  "$(q 'select(.kind == "CronJob") | .metadata.name + "=" + ((.spec.suspend // false) | tostring)')"
eq 'horaires' 'opencloud-restauration=0 13 1 * * opencloud-restic-backup=15 23 * * * opencloud-restic-maintenance=15 12 * * 0' \
  "$(q 'select(.kind == "CronJob") | .metadata.name + "=" + .spec.schedule')"
# Comptes et réglages (`config`) avec les fichiers : l'un sans l'autre ne se restaure pas.
eq 'dossiers copiés' '/source/opencloud/config /source/opencloud/data' "$(q "$(cj opencloud-restic-backup) | $pod.containers[].env[] | select(.name == \"SOURCES\") | .value")"
eq 'aucune exclusion' '' "$(q "$(cj opencloud-restic-backup) | $pod.containers[].env[] | select(.name == \"EXCLUDES\") | .value")"
eq 'conservation' 'KEEP_DAILY=7 KEEP_MONTHLY=12 KEEP_WEEKLY=5' "$(q "$(cj opencloud-restic-maintenance) | $pod.containers[].env[] | select(.name | test(\"^KEEP_\")) | .name + \"=\" + .value")"
eq 'volume lu seulement' true "$(q "$(cj opencloud-restic-backup) | $pod.volumes[] | select(.name == \"source\") | .persistentVolumeClaim.readOnly")"
eq 'montage lu seulement' true "$(q "$(cj opencloud-restic-backup) | $pod.containers[].volumeMounts[] | select(.name == \"source\") | .readOnly")"
eq 'une reprise après panne' 1 "$(q "$(cj opencloud-restic-backup) | .jobTemplate.spec.backoffLimit")"
eq 'essai sans volume de production' '' "$(q "$(cj opencloud-restauration) | $pod.volumes[] | select(has(\"persistentVolumeClaim\")) | .name")"
eq 'maintenance sans base' 0 "$(q "$(cj opencloud-restic-maintenance) | $pod.containers[].env[] | select(.name == \"DB_DRYRUN\") | .value")"
eq 'dépôt' '/homelab-backup-restic/opencloud' "$(q 'select(.kind == "ExternalSecret") | .spec.target.template.data.RESTIC_REPOSITORY' | sed 's/.*}}//')"

# Authentik : population ET PKCE.
eq 'tuile' https://fichiers.smadja.dev "$(yq -r '.entries[] | select(.model == "authentik_core.application") | .attrs.meta_launch_url' "$bp")"
provider='.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs'
eq 'client' 'opencloud public hashed_user_id' "$(yq -r "$provider | .client_id + \" \" + .client_type + \" \" + .sub_mode" "$bp")"
eq 'redirections' 'http://127\.0\.0\.1:[0-9]+=regex https://fichiers.smadja.dev/=strict https://fichiers.smadja.dev/oidc-callback.html=strict https://fichiers.smadja.dev/oidc-silent-redirect.html=strict oc://android.opencloud.eu=strict oc://ios.opencloud.eu=strict' \
  "$(q "$provider | .redirect_uris[] | .url + \"=\" + .matching_mode" "$bp")"
eq 'toutes les règles' all "$(yq -r '.entries[] | select(.model == "authentik_core.application") | .attrs.policy_engine_mode' "$bp")"
eq 'règles liées' 'opencloud_pkce opencloud_populations' "$(q '.entries[] | select(.model == "authentik_policies.policybinding") | .identifiers.policy' "$bp")"
for regle in opencloud-pkce opencloud-populations; do
  yq -r ".entries[] | select(.identifiers.name == \"$regle\") | .attrs.expression" "$bp" >"$tmp/$regle.py"
done
python3 -I - "$tmp" <<'PY'
import pathlib, sys, textwrap
from types import SimpleNamespace as N

def regle(nom):
    portee = {"ak_is_group_member": lambda u, name: name in u.groupes}
    corps = pathlib.Path(sys.argv[1], nom + ".py").read_text()
    exec("def f(request):\n" + textwrap.indent(corps, "    "), portee)
    return lambda groupes=(), **c: portee["f"](N(user=N(groupes=groupes), context=c))

pkce, pop = regle("opencloud-pkce"), regle("opencloud-populations")
code = {"oauth_response_type": "code"}
assert pkce() is True
assert pkce(**code, oauth_code_challenge="x", oauth_code_challenge_method="S256") is True
assert not pkce(**code, oauth_code_challenge=None, oauth_code_challenge_method="S256")
assert not pkce(**code, oauth_code_challenge="x", oauth_code_challenge_method="plain")
for groupe, admis in {"family": 1, "professional": 1, "authentik-admins": 1, "friends": 0, "agent-ops": 0}.items():
    assert pop([groupe]) == bool(admis), groupe
PY
# NetBird : le routeur atteint ce namespace par la règle Gateway.
eq 'NetBird' opencloud "$(q '.spec.egress[] | .toEndpoints[]? | .matchExpressions[]? | .values[]? | select(. == "opencloud")' "$repo/k8s/clusters/homelab/netbird-router/ciliumnetworkpolicy.yaml")"

python3 -I "$repo/tests/harness/opencloud_sauvegarde_test.py" >"$tmp/py.log" 2>&1 || { cat "$tmp/py.log" >&2; exit 1; }
echo 'OPENCLOUD_CONTRACT=PASS'
