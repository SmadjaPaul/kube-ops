#!/usr/bin/env bash
# PLT-725 : contrat des overlays RHDH inertes (AI Catalog, Scorecards, vues operationnelles).
# Les exemples vivent sous tests/fixtures/rhdh-plugins/ : hors Argo, hors ApplicationSet, hors
# kustomization active. Ce controle prouve, sans cluster ni chart : overlays inertes ; packages
# epingles par digest, presents dans l'index epingle (plugin-catalog-index:2.1) ; AI Catalog
# sans image dans l'index 2.1 ; trois indicateurs pilotes Scorecards avec source, date et
# niveau de preuve, unknown si la preuve manque ; vues operationnelles en lecture seule, sans
# cluster, instance, jeton ni identifiant reel ; budget memoire sous 2 Gio ; rendu hors ligne.
# Lecture seule : aucun secret, aucun acces cluster, aucune ecriture dans le depot.
set -euo pipefail
cd "$(dirname "$0")/../.."

FIXTURES=tests/fixtures/rhdh-plugins
LIVE=k8s/applications/platform/rhdh-poc/values.yaml

fail() { echo "RHDH_OVERLAY_CONTRACT=FAIL $*" >&2; exit 1; }

command -v kustomize >/dev/null 2>&1 || { echo "RHDH_OVERLAY_CONTRACT=BLOCKED reason=kustomize_missing" >&2; exit 2; }
[[ -d "$FIXTURES" ]] || fail "reason=missing_fixtures path=$FIXTURES"

# --- inerte : aucune reference, aucun descripteur ------------------------------------
if grep -rIl --exclude-dir=.git -e "$FIXTURES" k8s/ .github/ 2>/dev/null | grep -q .; then
  fail "reason=overlay_referenced_by_active_manifests path=$FIXTURES"
fi
[[ -z "$(find "$FIXTURES" -name 'argocd-app*.yaml')" ]] || fail "reason=overlay_carries_argo_descriptor"

# --- rendu hors ligne : chaque overlay se rend sans reseau ni cluster -----------------
tmp="$(mktemp -d "${TMPDIR:-/tmp}/rhdh-overlays.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
for overlay in "$FIXTURES"/*/values-overlay.yaml; do
  name="$(basename "$(dirname "$overlay")")"
  mkdir -p "$tmp/$name"
  cp "$overlay" "$tmp/$name/values-overlay.yaml"
  printf 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nconfigMapGenerator:\n  - name: rhdh-overlay\n    files:\n      - values-overlay.yaml\ngeneratorOptions:\n  disableNameSuffixHash: true\n' >"$tmp/$name/kustomization.yaml"
  kustomize build "$tmp/$name" >"$tmp/$name/rendered.yaml" || fail "reason=offline_render_failed overlay=$name"
  grep -q 'values-overlay.yaml' "$tmp/$name/rendered.yaml" || fail "reason=offline_render_empty overlay=$name"
done

# --- schemas, compatibilite, preuves ---------------------------------------------------
python3 -I - "$FIXTURES" "$LIVE" <<'PY' || exit 1
import json, os, re, subprocess, sys, yaml
FIX, LIVE = sys.argv[1], sys.argv[2]
errors = []
def check(cond, msg):
    if not cond: errors.append(msg)
def load(path):
    with open(path, encoding='utf-8') as handle: return list(yaml.safe_load_all(handle))
def overlay(name):
    return load(os.path.join(FIX, name, 'values-overlay.yaml'))[0] or {}
def overlays():
    return [n for n in sorted(os.listdir(FIX)) if os.path.isfile(os.path.join(FIX, n, 'values-overlay.yaml'))]
def has_no_targets(config, locator_key, target_key):
    locators = config.get(locator_key, [])
    return isinstance(locators, list) and all(
        isinstance(locator, dict) and locator.get(target_key, []) == []
        for locator in locators
    )
def enabled_topology_plugins(plugins):
    topology_repo = 'oci://quay.io/rhdh/backstage-community-plugin-topology'
    return [plugin for plugin in plugins
            if str(plugin.get('package', '')).split('@', 1)[0] == topology_repo
            and plugin.get('enabled') is True]

index = load(os.path.join(FIX, 'pinned-index.yaml'))[0]
pinned = {e['package']: e for e in index['packages']}

# 1. Package dynamique epingle par digest, present dans l'index epingle, desactive.
digests = {}
for name in overlays():
    for plugin in overlay(name).get('dynamicPlugins', {}).get('plugins', []):
        pkg = plugin['package']
        check(re.fullmatch(r'oci://[a-z0-9./-]+@sha256:[0-9a-f]{64}', pkg) is not None, f'{name}: package non epingle: {pkg}')
        repo = pkg[len('oci://'):].split('@')[0]
        check(repo in pinned, f'{name}: package absent de l index epingle: {repo}')
        if repo in pinned:
            check(pinned[repo]['digest'] == pkg.split('@')[1], f'{name}: digest different de l index epingle: {repo}')
            digests[repo] = pinned[repo]['digest']
        check(plugin.get('enabled') is False, f'{name}: plugin actif dans un overlay inerte: {pkg}')

# 2. AI Catalog : aucune image dans l index 2.1, donc aucune activation possible.
ai = overlay('ai-catalog')
check(not ai.get('dynamicPlugins'), 'ai-catalog: overlay declare des plugins dynamiques')
check('@red-hat-developer-hub/backstage-plugin-ai-catalog' in index.get('absent', []), 'ai-catalog: absence non declaree dans l index epingle')

# 3. Fixtures AI Catalog : schema, annotations exigees, vocabulaire du SDK.
CATS = {'agent', 'skill', 'rule', 'mcp-server', 'ai-model', 'model-server'}
ANN = ('rhdh.io/ai-asset-category', 'rhdh.io/ai-asset-version', 'rhdh.io/ai-asset-source')
AI_KINDS = {'AiResource', 'AiModelServerAPI'}
allowed = ai.get('appConfig', {}).get('catalog', {}).get('rules', [{}])[0].get('allow', [])
kinds = set()
for entity in load(os.path.join(FIX, 'ai-catalog', 'entities.yaml')):
    if not entity: continue
    kind, meta = entity.get('kind'), entity.get('metadata', {})
    kinds.add(kind)
    check(kind in allowed, f'ai-catalog: kind non autorise par l overlay: {kind}')
    check('atlas' not in json.dumps(entity).lower(), f'ai-catalog: dependance a la livraison Atlas: {meta.get("name")}')
    for link in meta.get('links', []):
        check('example.com' in link.get('url', ''), f'ai-catalog: identifiant reel dans un lien: {link.get("url")}')
    if kind not in AI_KINDS: continue
    ann = meta.get('annotations', {})
    check(all(ann.get(key) for key in ANN), f'ai-catalog: annotations exigees absentes sur {kind} {meta.get("name")}')
    check(ann.get('rhdh.io/ai-asset-category') in CATS, f'ai-catalog: categorie hors vocabulaire: {ann.get("rhdh.io/ai-asset-category")}')
    check(bool(re.fullmatch(r'\d+\.\d+\.\d+', str(ann.get('rhdh.io/ai-asset-version', '')))), f'ai-catalog: version non semver: {ann.get("rhdh.io/ai-asset-version")}')
check(AI_KINDS <= kinds, f'ai-catalog: kinds du SDK manquants: {sorted(AI_KINDS - kinds)}')

# 4. Scorecards : trois indicateurs pilotes, source/date/niveau de preuve, unknown si absent.
LEVELS = {'STATIC', 'CI', 'RECONCILED', 'RUNTIME', 'USER'}
FORBIDDEN = ('score', 'green', 'success', 'pass', 'value', 'weight')
indicators = load(os.path.join(FIX, 'scorecards', 'indicators.yaml'))[0]['indicators']
check(len(indicators) == 3, f'scorecards: {len(indicators)} indicateurs pilotes au lieu de 3')
seen = set()
for ind in indicators:
    ident = ind.get('id', '')
    check(re.fullmatch(r'[a-z0-9-]+', ident) is not None, f'scorecards: identifiant invalide: {ident}')
    check(ident not in seen, f'scorecards: identifiant repete: {ident}')
    seen.add(ident)
    for key in FORBIDDEN:
        check(key not in ind, f'scorecards: score invente ({key}) sur {ident}')
    source, status = ind.get('source', ''), ind.get('status')
    check(status in {'declared', 'absent', 'unknown'}, f'scorecards: statut inconnu sur {ident}: {status}')
    date, level = ind.get('date'), ind.get('proofLevel')
    if status == 'unknown':
        check(not source and not date and not level, f'scorecards: unknown avec source, date ou niveau de preuve sur {ident}')
        continue
    check(bool(source), f'scorecards: source absente sur {ident}')
    tracked = subprocess.run(['git', 'ls-files', '--error-unmatch', source], capture_output=True, text=True).returncode == 0
    check(tracked, f'scorecards: source non suivie par Git: {source}')
    check(bool(re.fullmatch(r'\d{4}-\d{2}-\d{2}', str(date))), f'scorecards: date invalide sur {ident}: {date}')
    check(level in LEVELS, f'scorecards: niveau de preuve inconnu sur {ident}: {level}')

# 5. Vues operationnelles : lecture seule, aucun cluster ni instance, aucun jeton.
ops = overlay('ops-views')
app = ops.get('appConfig', {})
check(has_no_targets(app.get('kubernetes', {}), 'clusterLocatorMethods', 'clusters'), 'ops-views: cluster declare dans un overlay inerte')
check(has_no_targets(app.get('argocd', {}), 'appLocatorMethods', 'instances'), 'ops-views: instance Argo CD declaree dans un overlay inerte')
check(not has_no_targets({'clusterLocatorMethods': [{'clusters': [{'name': 'synthetic'}]}]}, 'clusterLocatorMethods', 'clusters'), 'ops-views: le garde doit détecter une cible Kubernetes active')
check(app.get('kubernetes', {}).get('serviceLocatorMethod', {}).get('type') == 'multiTenant', 'ops-views: serviceLocatorMethod multiTenant attendu')
serialized = yaml.safe_dump(ops)
for forbidden in ('serviceAccountToken', 'caData', 'skipTLSVerify: true', 'password', 'token:'):
    check(forbidden not in serialized, f'ops-views: credential ou contournement present: {forbidden}')
check('intelligent-assistant' not in serialized, 'ops-views: Intelligent Assistant reference')
check('orchestrator' not in serialized, 'ops-views: Orchestrator reference')

# 5b. Futur overlay lecture seule : préparé, inerte, permissions Kubernetes explicites.
readonly_dir = os.path.join(FIX, 'readonly-integrations')
readonly_overlay = load(os.path.join(readonly_dir, 'values-overlay.yaml'))[0] or {}
readonly_rbac = load(os.path.join(readonly_dir, 'kubernetes-rbac.yaml'))
argocd_proposal = load(os.path.join(readonly_dir, 'argocd-rbac-proposal.yaml'))[0] or {}
argocd_descriptor = load('k8s/applications/platform/rhdh-poc/argocd-app.yaml')[0] or {}
apps_applicationset = load('k8s/bootstrap/argocd-root/apps-applicationset.yaml')[0] or {}
check(not readonly_overlay.get('dynamicPlugins'), 'readonly-integrations: aucun plugin ne doit être activable par l overlay')
ro_app = readonly_overlay.get('appConfig', {})
check(has_no_targets(ro_app.get('kubernetes', {}), 'clusterLocatorMethods', 'clusters'), 'readonly-integrations: cluster Kubernetes déclaré')
check(has_no_targets(ro_app.get('argocd', {}), 'appLocatorMethods', 'instances'), 'readonly-integrations: instance Argo CD déclarée')
check('topology' not in readonly_overlay, 'readonly-integrations: aucune clé Topology hors schema du chart')
verbs = {'get', 'list', 'watch'}
allowed_groups = {'', 'apps', 'batch', 'autoscaling', 'networking.k8s.io', 'metrics.k8s.io'}
expected_rules = {
    ('', ('limitranges', 'pods', 'resourcequotas', 'services'), ('get', 'list', 'watch')),
    ('apps', ('daemonsets', 'deployments', 'replicasets', 'statefulsets'), ('get', 'list', 'watch')),
    ('batch', ('cronjobs', 'jobs'), ('get', 'list', 'watch')),
    ('autoscaling', ('horizontalpodautoscalers',), ('get', 'list', 'watch')),
    ('networking.k8s.io', ('ingresses',), ('get', 'list', 'watch')),
    ('metrics.k8s.io', ('pods',), ('get', 'list')),
}
def exact_readonly_rules(rules):
    if len(rules) != len(expected_rules):
        return False
    actual = set()
    for rule in rules:
        groups = tuple(sorted(rule.get('apiGroups', [])))
        if len(groups) != 1:
            return False
        resources = tuple(sorted(rule.get('resources', [])))
        rule_verbs = tuple(sorted(rule.get('verbs', [])))
        if not set(rule_verbs) <= verbs or not set(groups) <= allowed_groups:
            return False
        if '*' in resources or '*' in rule.get('resourceNames', []):
            return False
        if 'secrets' in resources or 'configmaps' in resources or 'pods/log' in resources:
            return False
        actual.add((groups[0], resources, rule_verbs))
    return actual == expected_rules

check(
    len(readonly_rbac) == 1 and isinstance(readonly_rbac[0], dict),
    'readonly-integrations: une seule ressource RBAC fixture YAML attendue',
)
for doc in readonly_rbac:
    if not isinstance(doc, dict): continue
    check(doc.get('kind') == 'Role', f"readonly-integrations: Role namespace attendu: {doc.get('kind')}")
    check(doc.get('metadata', {}).get('namespace') == 'rhdh-poc', 'readonly-integrations: namespace RBAC inattendu')
    check(doc.get('metadata', {}).get('name') == 'rhdh-kubernetes-readonly', 'readonly-integrations: nom RBAC inattendu')
    rules = doc.get('rules', [])
    check(exact_readonly_rules(rules), 'readonly-integrations: règles non exactes ou trop permissives')
    check(bool(doc.get('rules')), 'readonly-integrations: règles RBAC absentes')
    mixed_rules = [dict(rule) for rule in rules]
    mixed_rules[0] = dict(mixed_rules[0])
    mixed_rules[0]['apiGroups'] = ['', 'apps']
    check(not exact_readonly_rules(mixed_rules), 'readonly-integrations: test négatif multi-apiGroup ignoré')
check(argocd_proposal.get('kind') == 'ConfigMap', 'readonly-integrations: proposition Argo CD doit rester une fixture ConfigMap inerte')
check(argocd_proposal.get('metadata', {}).get('name') == 'rhdh-readonly-rbac-proposal', 'readonly-integrations: nom de la proposition Argo CD incorrect')
check(argocd_proposal.get('metadata', {}).get('namespace') == 'argocd', 'readonly-integrations: namespace Argo CD incorrect')
argocd_name_template = apps_applicationset.get('spec', {}).get('template', {}).get('metadata', {}).get('name')
check(argocd_name_template == 'app-{{ .name }}', f'readonly-integrations: template de nom Application inattendu: {argocd_name_template}')
argocd_generated_name = 'app-' + argocd_descriptor.get('name', '')
argocd_scope = f"{argocd_descriptor.get('project', 'apps')}/{argocd_generated_name}"
check(argocd_scope == 'apps/app-rhdh-poc', f'readonly-integrations: scope Argo CD ne correspond plus à l application RHDH: {argocd_scope}')
argocd_policy = argocd_proposal.get('data', {}).get('policy.csv', '').splitlines()
check(argocd_policy == [
    f'p, role:rhdh-poc-readonly, applications, get, {argocd_scope}, allow',
    'p, role:rhdh-poc-readonly, projects, get, apps, allow',
], f'readonly-integrations: policy Argo CD inattendue: {argocd_policy}')
check('policy.default' not in argocd_proposal.get('data', {}), 'readonly-integrations: ne pas modifier le rôle par défaut Argo CD')
actions = ro_app.get('backend', {}).get('actions', {}).get('pluginSources', [])
check('backstage-community-argocd' not in actions, 'readonly-integrations: actions Argo CD exposées via MCP')
ro_serialized = yaml.safe_dump(readonly_overlay) + yaml.safe_dump(readonly_rbac) + yaml.safe_dump(argocd_proposal)
for forbidden in ('serviceAccountToken', 'caData', 'skipTLSVerify: true', 'password:', 'token:'):
    check(forbidden not in ro_serialized, f'readonly-integrations: credential/config dangereuse: {forbidden}')
live = load(LIVE)[0] or {}
check(live.get('intelligentAssistant', {}).get('enabled') is False, 'live: Intelligent Assistant actif')
live_app = live.get('appConfig', {})
live_action_sources = live_app.get('backend', {}).get('actions', {}).get('pluginSources', [])
check(not any('argocd' in str(source).lower() for source in live_action_sources), f'live: actions Argo CD exposées via MCP: {live_action_sources}')
# Kubernetes branché en lecture seule ; Argo CD sans instance (jusqu'à PLT-731). Les fixtures restent inertes.
# Un cluster, jeton projeté du ServiceAccount (jamais de jeton ni de CA en ligne), configmaps hors objectTypes.
live_k8s = live_app.get('kubernetes', {})
live_clusters = [c for loc in live_k8s.get('clusterLocatorMethods', []) for c in loc.get('clusters', [])]
check(len(live_clusters) == 1 and live_clusters[0].get('name') == 'homelab', f'live: un seul cluster homelab attendu: {live_clusters}')
for cluster in live_clusters:
    check(cluster.get('authProvider') == 'serviceAccount', 'live: authProvider Kubernetes autre que serviceAccount')
    check(cluster.get('skipTLSVerify') is False, 'live: skipTLSVerify doit rester false')
    check(not {'serviceAccountToken', 'caData', 'token'} & set(cluster), 'live: jeton ou CA en ligne dans la config Kubernetes')
check('objectTypes' in live_k8s and not {'configmaps', 'events'} & set(live_k8s['objectTypes']), 'live: objectTypes doit exclure configmaps')
check(has_no_targets(live_app.get('argocd', {}), 'appLocatorMethods', 'instances'), 'live: instance Argo CD déclarée (attendre PLT-731)')
check('ARGOCD_AUTH_TOKEN' not in open(LIVE, encoding='utf-8').read() and 'rhdh-poc-argocd' not in open(LIVE, encoding='utf-8').read(), 'live: référence à un jeton Argo CD')
check(live.get('serviceAccount', {}).get('name') == 'rhdh-poc-k8s-readonly' and live['serviceAccount'].get('create') is True, 'live: ServiceAccount dédié attendu')
# Droits : un ClusterRole lu seulement par des RoleBindings dans une liste fermée ; aucun ClusterRoleBinding.
ALLOWED_NAMESPACES = {'rhdh-poc', 'home-assistant'}
rbac_docs = [d for d in load('k8s/infrastructure/security/rhdh-readonly/rbac.yaml') + load('k8s/applications/platform/rhdh-poc/rolebinding.yaml') if d]
cluster_role = next((d for d in rbac_docs if d.get('kind') == 'ClusterRole'), {})
bindings = [d for d in rbac_docs if d.get('kind') == 'RoleBinding']
check(not any(d.get('kind') == 'ClusterRoleBinding' for d in rbac_docs), 'live: ClusterRoleBinding interdit')
check(len(bindings) + 1 == len(rbac_docs), 'live: rbac.yaml et rolebinding.yaml ne contiennent qu un ClusterRole et des RoleBindings')
check({b['metadata']['namespace'] for b in bindings} == ALLOWED_NAMESPACES and len(bindings) == len(ALLOWED_NAMESPACES), f'live: RoleBindings hors liste fermée {sorted(ALLOWED_NAMESPACES)}')
for b in bindings:
    check(b.get('subjects') == [{'kind': 'ServiceAccount', 'name': 'rhdh-poc-k8s-readonly', 'namespace': 'rhdh-poc'}], 'live: sujet de la liaison inattendu')
    check(b.get('roleRef', {}).get('name') == 'rhdh-poc-readonly' and b['roleRef'].get('kind') == 'ClusterRole', 'live: roleRef inattendu')
live_rules = {(tuple(r['apiGroups']), tuple(sorted(r['resources'])), tuple(sorted(r['verbs']))) for r in cluster_role.get('rules', [])}
read = ('get', 'list', 'watch')
check(live_rules == {
    (('',), ('pods', 'services'), read),
    (('apps',), ('deployments', 'replicasets', 'statefulsets'), read),
    (('batch',), ('cronjobs', 'jobs'), read),
    (('networking.k8s.io',), ('ingresses',), read),
    (('gateway.networking.k8s.io',), ('httproutes',), read),
}, f'live: règles du ClusterRole rhdh-poc-readonly inattendues: {live_rules}')
check(len(cluster_role.get('rules', [])) == 5, 'live: 5 règles attendues')
all_resources = {res for r in cluster_role.get('rules', []) for res in r['resources']}
check(not {'events', 'pods/log', 'secrets', 'configmaps', 'pods/exec'} & all_resources, 'live: ressource interdite dans le ClusterRole')
# Argo CD : aucun compte rhdh tant que PLT-731 n'est pas actif.
argocd_text = open('k8s/infrastructure/controllers/argocd/values.yaml', encoding='utf-8').read()
check('accounts.rhdh' not in argocd_text and 'g, rhdh,' not in argocd_text, 'live: compte Argo CD rhdh interdit avant PLT-731')
live_plugin_entries = live.get('dynamicPlugins', {}).get('plugins', [])
for plugin in live_plugin_entries:
    plugin_config = plugin.get('pluginConfig', {})
    if 'kubernetes' in plugin_config:
        check(has_no_targets(plugin_config['kubernetes'], 'clusterLocatorMethods', 'clusters'), f"live: cible Kubernetes déclarée par {plugin.get('package')}")
    if 'argocd' in plugin_config:
        check(has_no_targets(plugin_config['argocd'], 'appLocatorMethods', 'instances'), f"live: instance Argo CD déclarée par {plugin.get('package')}")
live_plugins = {p['package']: p for p in live_plugin_entries}
check(bool(pinned.get('quay.io/rhdh/backstage-community-plugin-topology', {}).get('digest')), 'live: Topology digest absent de l index pinne')
check(not enabled_topology_plugins(live_plugin_entries), 'live: Topology ne doit pas être activé, quel que soit son digest')
check(enabled_topology_plugins([{'package': 'oci://quay.io/rhdh/backstage-community-plugin-topology@sha256:' + '0' * 64, 'enabled': True}]), 'live: le garde Topology doit détecter un autre digest actif')
scorecard_pkgs = {
    'quay.io/rhdh/red-hat-developer-hub-backstage-plugin-scorecard': 'sha256:51c58070557a1391ab7471a142eedbbad0db485030b296c21221c9985ee1ef99',
    'quay.io/rhdh/red-hat-developer-hub-backstage-plugin-scorecard-backend': 'sha256:2803980ce5d2f5aeeeff9af2f829f3ba521cb242d428e713a2448854d6a435d0',
    'quay.io/rhdh/red-hat-developer-hub-backstage-plugin-scorecard-backend-module-filecheck': 'sha256:094503b0a8000d645caa131e69e135c80394e627e3e12818afce6601ccf62539',
}
for repo, digest in scorecard_pkgs.items():
    package = f'oci://{repo}@{digest}'
    check(live_plugins.get(package, {}).get('enabled') is True, f'live: Scorecards package missing/disabled: {repo}')
    check(pinned.get(repo, {}).get('digest') == digest, f'live: Scorecards package not pinned to index digest: {repo}')
scorecard_cfg = live.get('appConfig', {}).get('scorecard', {}).get('metricProviders', {}).get('filecheck', {}).get('fileExistence', {}).get('options', {}).get('files', {})
check(scorecard_cfg == {'mise-lock': 'mise.lock'}, f'live: attendu le seul check de lock sans version dupliquée, trouvé {scorecard_cfg}')
check(live_plugins.get('oci://quay.io/rhdh/red-hat-developer-hub-backstage-plugin-scorecard-backend@sha256:2803980ce5d2f5aeeeff9af2f829f3ba521cb242d428e713a2448854d6a435d0', {}).get('pluginConfig', {}).get('scorecard', {}).get('dataRetentionDays') == 365, 'live: rétention Scorecards inattendue')

search_pkg = 'oci://ghcr.io/redhat-developer/rhdh-plugin-export-overlays/backstage-plugin-search-backend-module-techdocs@sha256:cf133fdd071973254c7552247deabe0d3292d7ad91ca34736786c5a7eaa665b6'
check(live_plugins.get(search_pkg, {}).get('enabled') is True, 'live: module de recherche TechDocs absent, désactivé ou digest différent')
search_schedule = live_app.get('search', {}).get('collators', {}).get('techdocs', {}).get('schedule', {})
check(search_schedule.get('frequency') == {'minutes': 10}, f'live: fréquence d indexation TechDocs inattendue: {search_schedule}')
check(live_app.get('search', {}).get('pg', {}).get('normalization') == 2, 'live: classement de recherche sans normalisation par la longueur')
check('pageLimit 3' in live_app.get('mcpActions', {}).get('instructions', ''), 'live: consigne de recherche MCP absente')
check('types%5B0%5D=techdocs' in open('k8s/applications/platform/rhdh-poc/smoke.yaml', encoding='utf-8').read(), 'live: sonde de recherche TechDocs absente du smoke')

# 6. Budget historique : portail + base, somme des requetes memoire sous 2 Gio.
def memory(value):
    value = str(value)
    return int(value[:-2]) * (1024 ** 2 if value.endswith('Mi') else 1024 ** 3 if value.endswith('Gi') else 1)
portal = live.get('resources', {}).get('requests', {}).get('memory')
database = live.get('postgresql', {}).get('primary', {}).get('resources', {}).get('requests', {}).get('memory')
check(memory(portal) + memory(database) < 2 * 1024 ** 3, 'budget: requetes memoire portail + base au-dessus de 2 Gio')
for name in overlays():
    check('resources' not in overlay(name), f'budget: l overlay {name} change les ressources du portail')

for error in errors:
    print(f'  FAIL {error}')
print(f'RHDH_OVERLAY_CONTRACT={"PASS" if not errors else "FAIL"} errors={len(errors)} packages={len(digests)}')
sys.exit(1 if errors else 0)
PY

echo "RHDH_OVERLAY_CONTRACT=PASS"
