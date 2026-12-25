#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
kustomize build "$repo/k8s/optional" >"$tmp/rendered.yaml"
rendered="$tmp/rendered.yaml"

# All forbidden patterns are POSIX EREs. Use the same portable grep already
# required by this contract, and treat read/regex/tool errors as failures even
# when the check is invoked inside an if condition.
forbidden_match() {
  local rc
  if grep -En -- "$@"; then
    return 0
  else
    rc=$?
    if [[ $rc == 1 ]]; then return 1; fi
    echo "forbidden-pattern scan failed (grep exit $rc)" >&2
    exit "$rc"
  fi
}

for required in \
  'name: e2e-lasuite' \
  'namespace: e2e-lasuite' \
  'name: e2e-personal-docs' \
  'name: e2e-personal-drive' \
  'name: e2e-personal-office' \
  'name: e2e-lasuite-docs-db' \
  'name: e2e-lasuite-drive-db' \
  'name: e2e-lasuite-yhub-db' \
  'docs-e2e.smadja.dev' \
  'drive-e2e.smadja.dev' \
  'office-e2e.smadja.dev' \
  'destinationPath: s3://lasuite-e2e-cnpg-backup/lasuite-e2e' \
  'R2_LASUITE_E2E_DOCS_ACCESS_KEY_ID' \
  'R2_LASUITE_E2E_DRIVE_ACCESS_KEY_ID' \
  'R2_LASUITE_E2E_CNPG_ACCESS_KEY_ID' \
  'AWS_STORAGE_BUCKET_NAME: lasuite-e2e-docs-media' \
  'AWS_STORAGE_BUCKET_NAME: lasuite-e2e-drive-media' \
  'destinationPath: s3://lasuite-e2e-cnpg-backup/lasuite-e2e' \
  'requests.cpu: 2500m' \
  'requests.memory: 8Gi' \
  'limits.cpu: "24"' \
  'limits.memory: 22Gi'; do
  grep -Fq "$required" "$rendered" || { echo "missing E2E contract: $required" >&2; exit 1; }
done

if forbidden_match 's3://homelab-backup-cnpg|lasuite-e2e.*(shared|production)|homelab-backup-cnpg/lasuite-e2e' "$rendered"; then
  echo 'E2E backups must use a dedicated bucket, not the shared production bucket' >&2
  exit 1
fi

if forbidden_match \
  'namespace: lasuite$|(^|[[:space:]])docs\.smadja\.dev([:/[:space:]]|$)|(^|[[:space:]])drive\.smadja\.dev([:/[:space:]]|$)|(^|[[:space:]])office\.smadja\.dev([:/[:space:]]|$)|name: personal-(docs|drive|office)(-|$)|name: lasuite-(docs|drive|yhub)-db|AWS_STORAGE_BUCKET_NAME: (lasuite|homelab-lasuite)-(docs|drive)(-media)?([[:space:]]|$)|s3://homelab-backup-cnpg/homelab/lasuite($|[^-])|(^|[[:space:]])automated:' "$rendered"; then
  echo 'production identity, URL, storage scope, or automatic sync leaked into E2E render' >&2
  exit 1
fi

if forbidden_match 'R2_LASUITE_(DOCS|DRIVE)_(ACCESS_KEY|SECRET_ACCESS_KEY)|R2_CNPG_WRITER_|R2_LASUITE_BACKUP_|homelab-backup-lasuite' "$rendered"; then
  echo 'production R2 credentials leaked into E2E render' >&2
  exit 1
fi
# La seule entite admise est `ingress` (Gateway Cilium), une fois, avec des ports declares.
entities="$(yq ea -r '[.. | select(tag == "!!map" and has("fromEntities"))] | .[] | (.fromEntities | join(",")) + " " + ((.toPorts[0].ports | length) | tostring)' "$rendered")"
if [ "$entities" != 'ingress 5' ] || forbidden_match 'toEntities:.*(world|all)|^[[:space:]]*- (world|all)$' "$rendered"; then
  echo "unexpected entity in the private E2E policy: $entities" >&2
  exit 1
fi

# Un patch Kustomize remplace toute la liste dataFrom d'un CRD : chaque generatorRef reste complet.
bad="$(yq ea -r '[.. | select(tag == "!!map" and has("generatorRef")) | .generatorRef | select((has("apiVersion") and has("kind") and has("name")) | not)] | .[].name' "$rendered")"
test -z "$bad" || { echo "incomplete generatorRef: $bad" >&2; exit 1; }

# Aucun service de production dans les valeurs E2E ; CronJob Drive : 52 caracteres au plus.
if forbidden_match 'http://personal-(docs|drive|office)' "$rendered"; then
  echo 'production service name leaked into E2E render' >&2
  exit 1
fi
long="$(yq ea -r 'select(.kind == "Application" and .metadata.name == "e2e-personal-drive") | .spec.source.helm | (.releaseName + "-backend-" + .valuesObject.backend.cronjobs[].name) | select(length > 52)' "$rendered")"
test -z "$long" || { echo "CronJob name too long: $long" >&2; exit 1; }
test "$(yq ea -r 'select(.kind == "Application" and .metadata.name == "e2e-personal-drive") | .spec.source.helm.valuesObject.backend.cronjobs | length' "$rendered")" -eq 4

# django-configurations lit un DictValue comme un litteral Python : `true` JSON bloque le demarrage.
test "$(grep -c 'EXTERNAL_API: .*:True' "$rendered")" -eq 2
if grep -En '(EXTERNAL_API|WOPI_COLLABORA_OPTIONS): .*: ?(true|false)' "$rendered"; then
  echo 'a Django dict value is not a Python literal' >&2
  exit 1
fi

# yhub interroge le backend Django : URL en HTTPS (SECURE_SSL_REDIRECT) et hote admis par ALLOWED_HOSTS.
docs_values='select(.kind == "Application" and .metadata.name == "e2e-personal-docs") | .spec.source.helm.valuesObject'
url="$(yq ea -r "$docs_values | .yhub.envVars.COLLABORATION_BACKEND_BASE_URL" "$rendered")"
hosts="$(yq ea -r "$docs_values | .backend.envVars.DJANGO_ALLOWED_HOSTS" "$rendered")"
case ",$hosts," in
  *",${url#https://},"*) ;;
  *) echo "yhub backend URL not served by Django: $url (allowed: $hosts)" >&2; exit 1 ;;
esac
case "$url" in https://*) ;; *) echo "yhub backend URL must be https: $url" >&2; exit 1 ;; esac

# Montee de version : chart et images montent ensemble (un vieux yhub ou worker echoue avec le chart suivant).
# La recette et la production portent chacune leur pas.
kustomize build "$repo/k8s/optional/lasuite" >"$tmp/prod.yaml"
for target in "$rendered:e2e-" "$tmp/prod.yaml:"; do
  file="${target%:*}" prefix="${target##*:}"
  for app in docs drive; do
    versions="$(yq ea -r "select(.kind == \"Application\" and .metadata.name == \"${prefix}personal-$app\") | .spec.source | (.targetRevision, (.helm.valuesObject | .. | select(tag == \"!!map\" and has(\"repository\")) | select(.repository | test(\"^lasuite/\")) | .tag))" "$file" | sort -u)"
    # La recette herite le depot des images de la base : sans lui, aucune image n'est lue.
    if [ -z "$versions" ] || [ "$(wc -l <<<"$versions")" -ne 1 ]; then
      echo "${prefix}personal-$app: chart and images differ: $versions" >&2
      exit 1
    fi
  done
  # Chart Docs 6.1 : des periodes de sonde sans commande y rendent une sonde HTTP sans chemin sur le worker.
  docs="select(.kind == \"Application\" and .metadata.name == \"${prefix}personal-docs\") | .spec.source.helm.valuesObject"
  if [ "$(yq ea -r "$docs | .backend.celery | has(\"probes\")" "$file")" != false ]; then
    echo "${prefix}personal-docs: the Celery worker must keep the chart probes" >&2
    exit 1
  fi
done

# Medias : /media/ ne sort que par le proxy, et chaque lecture passe par media-auth du backend.
media="$repo/k8s/optional/lasuite/media.yaml"
test "$(grep -c 'name: e2e-lasuite-media' "$rendered")" -ge 3
test "$(grep -c 'value: /media/$' "$rendered")" -eq 2
test "$(grep -c '^      location /media/' "$media")" -eq 3
test "$(grep -c '^        auth_request /media-auth;' "$media")" -eq 3
if forbidden_match 'AWS_(S3_)?(SECRET_)?ACCESS_KEY' "$media"; then
  echo 'the media proxy must not hold any S3 credential' >&2
  exit 1
fi
# La production rend le meme proxy, avec ses noms, et ses deux routes /media/ y menent.
test "$(grep -c 'value: /media/$' "$tmp/prod.yaml")" -eq 2
test "$(yq ea -r 'select(.kind == "HTTPRoute") | .spec.rules[] | select(.matches[0].path.value == "/media/") | .backendRefs[0].name' "$tmp/prod.yaml" | grep -c '^lasuite-media$')" -eq 2
env="$(yq ea -r 'select(.kind == "Deployment" and .metadata.name == "lasuite-media") | .spec.template.spec.containers[0].env[] | .value // .valueFrom.secretKeyRef.name' "$tmp/prod.yaml" | tr '\n' ' ')"
if grep -q e2e <<<"$env"; then echo "E2E value in the production media proxy: $env" >&2; exit 1; fi

# Drills hors Kustomization : jamais un bucket, un secret ou un namespace de production.
# Kubernetes ne resout $(VAR) dans une valeur d'env que si VAR est declaree avant, dans le meme conteneur.
# shellcheck disable=SC2016
unresolved_refs='.spec.template.spec | ((.initContainers // []) + .containers)[] | .name as $c | (.env // []) as $e
  | range($e | length) as $i | ($e[$i].value // "" | scan("\\$\\(([A-Za-z_][A-Za-z0-9_]*)\\)") | .[0]) as $v
  | select([$e[:$i][].name] | index($v) | not) | "\($c): $(\($v))"'
# Auto-test : une reference declaree apres son usage reste litterale et doit etre signalee.
# shellcheck disable=SC2016
test -n "$(echo '{"spec":{"template":{"spec":{"containers":[{"name":"c","env":[{"name":"B","value":"$(A)"},{"name":"A","value":"a"}]}]}}}}' | jq -r "$unresolved_refs")"
for drill in "$repo"/k8s/optional/lasuite-e2e/*restore-drill.yaml; do
  if forbidden_match 'homelab-|namespace: lasuite([[:space:]}]|$)|R2_CNPG_WRITER|name: lasuite-|lasuite-(docs|drive)(-media)?:' "$drill"; then
    echo "production scope leaked into a restore drill: ${drill##*/}" >&2
    exit 1
  fi
  # Liste positive : objets, secrets et buckets de la recette seulement.
  outside="$(
    yq ea -r 'select(.metadata.namespace != "e2e-lasuite") | .kind + "/" + .metadata.name' "$drill"
    yq ea -r 'explode(.) | .. | select(tag == "!!map" and has("secretKeyRef")) | .secretKeyRef.name | select(test("^e2e-lasuite-") | not)' "$drill"
    { grep -oE '\b(docs|drive):[a-z0-9][a-z0-9-]*|R2_ENDPOINT\)/[a-z0-9-]+' "$drill" || true; } |
      sed -E 's#^(docs|drive):##; s#^R2_ENDPOINT\)/##' | { grep -v '^lasuite-e2e-' || true; }
  )"
  test -z "$outside" || { echo "restore drill outside the E2E scope: ${drill##*/}: $outside" >&2; exit 1; }
  yq ea -o=json -I=0 'explode(.) | select(.kind == "Job")' "$drill" >"$tmp/jobs.json"
  unresolved="$(jq -r "$unresolved_refs" "$tmp/jobs.json")"
  test -z "$unresolved" || { echo "env reference left literal by Kubernetes: ${drill##*/}: $unresolved" >&2; exit 1; }
done

grep -Fq 'tests/harness/lasuite-e2e-contract-test.sh' "$repo/scripts/check-bash-tests-ci.list"
auth_extra="$repo/k8s/infrastructure/auth/authentik/extra/kustomization.yml"
auth_values="$repo/k8s/infrastructure/auth/authentik/values.yaml"
auth_rbac="$repo/k8s/infrastructure/auth/authentik/extra/eso-k8s-reader-rbac.yaml"
blueprint="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-lasuite-e2e.yaml"
oidc="$repo/k8s/infrastructure/auth/authentik/extra/lasuite-e2e-oidc.yaml"
# Activation autorisee (PRD-52) : blueprint instancie, sources T3 cablees pour les deux seuls
# lecteurs (Authentik par envFrom, ESO par k8s-auth).
if grep -Fq 'blueprints.goauthentik.io/instantiate' "$blueprint"; then
  echo 'E2E blueprint must be instantiated' >&2
  exit 1
fi
grep -Eq '^  - lasuite-e2e-oidc\.yaml$' "$auth_extra"
grep -Eq '^      - \./blueprints/apps-lasuite-e2e\.yaml$' "$auth_extra"
for app in docs drive; do
  grep -Eq "^        name: oidc-e2e-lasuite--$app\$" "$auth_values"
  grep -Eq "^      - oidc-e2e-lasuite--$app\$" "$auth_rbac"
done
test "$(grep -c 'argocd.argoproj.io/sync-wave: "-1"' "$oidc")" -eq 4
# Le client E2E ne recoit jamais un secret ni un callback de production.
if forbidden_match 'LASUITE_(DOCS|DRIVE)_OIDC|https://(docs|drive)\.smadja\.dev' "$blueprint" "$oidc"; then
  echo 'production OIDC secret or callback leaked into E2E' >&2
  exit 1
fi
if forbidden_match 'oidc-lasuite--|(client_id|OIDC_RP_CLIENT_ID): lasuite-(docs|drive)([^-a-z0-9]|$)' "$blueprint" "$oidc" "$rendered"; then
  echo 'production OIDC source or client_id leaked into E2E' >&2
  exit 1
fi
grep -Fq 'trois buckets dédiés' "$repo/k8s/optional/lasuite-e2e/README.md"
grep -Fq 's3://lasuite-e2e-cnpg-backup/lasuite-e2e/' "$repo/k8s/optional/lasuite-e2e/README.md"
grep -Fq 'Supprimer uniquement les Applications `e2e-personal-docs`' "$repo/k8s/optional/lasuite-e2e/README.md"

grep -Fq 'path: k8s/optional' "$repo/k8s/bootstrap/argocd-root/lasuite-e2e-application.yaml"
if forbidden_match '^[[:space:]]+automated:' "$repo/k8s/bootstrap/argocd-root/lasuite-e2e-application.yaml"; then
  echo 'lasuite-e2e Argo Application must remain manual-sync' >&2
  exit 1
fi
grep -Fq 'https://docs-e2e.smadja.dev/api/v1.0/callback/' "$blueprint"
grep -Fq 'https://drive-e2e.smadja.dev/api/v1.0/callback/' "$blueprint"
grep -Fq 'client_id: lasuite-docs-e2e' "$blueprint"
grep -Fq 'client_id: lasuite-drive-e2e' "$blueprint"
grep -Fq '[scope_name, "groups"]' "$blueprint"
grep -Fq '[name, "family"]' "$blueprint"
grep -Fq '[name, "authentik-admins"]' "$blueprint"
echo 'LASUITE_E2E_ISOLATION=PASS'
