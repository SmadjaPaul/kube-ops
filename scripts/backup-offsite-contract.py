#!/usr/bin/env python3
"""PLT-264: Longhorn R2 backups are opt-in and must match the data classes.

PLT-1099: a rebuildable volume is copied by nothing, neither Longhorn nor Velero.

Without argument: Git only (CI). With `--volumes FILE|-`: also reads
`kubectl get volumes.longhorn.io -n longhorn-system -o json` (read only) and
fails if a bound IRREPLACEABLE or USEFUL volume is not selected.
"""
import importlib.util
import json
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
KEEP = {'IRREPLACEABLE', 'USEFUL'}
GROUP = 'recurring-job-group.longhorn.io/offsite'
WEEKLY = 'recurring-job-group.longhorn.io/offsite-weekly'
JOB = 'recurring-job.longhorn.io/persistent-offsite-backup'
SOURCE = 'recurring-job.longhorn.io/source'
# Namespaces whose volume names are generated and never backed up.
DYNAMIC = ('optio', 'arc-runners', 'pr-')
# PLT-1099 (owner decision, 2026-12-26, D-2026-12-26-09): never backed up again, by any mechanism. A new data
# class does not reopen the backup: this list changes only with a new decision.
# D-2027-01-01-02 lifts it for the BookOrbit database only (bookorbit-postgresql-1, IRREPLACEABLE): its files
# (bookorbit-data) stay in NEVER, and no Job, snapshot or PVC copy may read them.
NEVER_NAMESPACES = ('optio', 'monitoring', 'trivy-system', 'arc-runners')
NEVER = {
    ('gpt-researcher', 'gpt-researcher-logs'),
    ('immich', 'redis-data-immich-redis-master-0'),
    ('karakeep', 'meilisearch-data-meilisearch-0'),
    ('media', 'bookorbit-data'),
    ('media', 'polyfin-cache'),
    ('media', 'polyfin-data'),
    ('media', 'polyfin-db-1'),
    ('mqtt', 'data-mosquitto-0'),
    ('pinepods', 'pinepods-backups'),
    ('pinepods', 'pinepods-downloads'),
    ('romm', 'romm-redis-data'),
    ('romm', 'romm-resources'),
    ('stirling-pdf', 'stirling-config'),
}
# Same decision for all of Polyfin, databases included: no copy by CNPG or by a job either.
# BookOrbit: the database is backed up by CNPG to R2 (D-2027-01-01-02, only this ObjectStore and cluster).
NEVER_CLUSTERS = {('media', 'polyfin-db')}
NEVER_APPS = re.compile(r'polyfin|bookorbit')
# Jobs and snapshots still may not read the BookOrbit database: only its CNPG archive to R2 is allowed.
NEVER_DATA = re.compile(r'\b(polyfin-(data|cache|db)|bookorbit-(data|postgresql))\b')
# The only backup store of BookOrbit: its database archive (D-2027-01-01-02). Any other store stays refused.
BOOKORBIT_STORE = ('media', 'bookorbit-r2-store')
# The key tasks of the assistants write one row per person in the Polyfin database over PostgreSQL (role without table
# right, k8s/applications/media/polyfin/assistant.yaml). They copy nothing: a name from this list passes only without a
# volume, a dump, a snapshot or a backup tool in its text.
# The same holds for BookOrbit (k8s/applications/media/bookorbit/assistant.yaml). Each name covers its own database only.
KEY_TASKS = {'polyfin-assistant': 'bookorbit', 'polyfin-assistant-grants': 'bookorbit',
             'bookorbit-assistant': 'polyfin', 'bookorbit-assistant-grants': 'polyfin'}
COPY_WORDS = re.compile(r'persistentVolumeClaim|pg_dump|pg_basebackup|barman|restic|kopia|velero|snapshot|rclone', re.I)
CNPG_BACKUP = re.compile(r'isWALArchiver|barman|ScheduledBackup|kind"?: *"?(Backup|ObjectStore|VolumeSnapshot)\b')
# Rebuildable, still copied by Velero on purpose. Never a volume of NEVER.
VELERO_KEPT = {
    ('ntfy', 'ntfy-data'): 'holds the ntfy users',
    ('opencode', 'opencode-workspace-pvc'): 'may hold work not pushed yet',
}
# A backup setting is read only in these kinds of a plain `.yaml` manifest. Anywhere else (List,
# kustomize patch, chart values, `.yml`, `.json`, policy) it is refused, except in UNREAD.
BACKUP_WORDS = re.compile(r'recurring-job(-group)?\.longhorn\.io|recurringJobSelector|velero\.io|kind"?: *"?Schedule\b')
READ_KINDS = {'PersistentVolumeClaim', 'StatefulSet', 'Cluster', 'Deployment', 'DaemonSet', 'Job', 'CronJob', 'Pod',
              'RecurringJob', 'StorageClass', 'Schedule', 'Backup', 'Restore'}
# These kinds only name the backup API, they back up nothing.
MENTION_KINDS = {'AppProject', 'ClusterRole', 'Role', 'PrometheusRule', 'ValidatingAdmissionPolicy'}
# Reviewed by hand on 2026-12-26, NOT checked here: a new line in these files escapes this check.
UNREAD = {
    'k8s/applications/platform/rustical-pilot/kustomization.yaml': 'deletes a Schedule',
    'k8s/infrastructure/auth/authentik/values.yaml': 'excludes a volume',
    'k8s/infrastructure/controllers/argocd/values.yaml': 'health check of a Backup',
    'k8s/infrastructure/controllers/velero/drills/atelier-video-restauration.yaml': 'restore check',
    'k8s/infrastructure/controllers/velero/restore-pvc-isolation.yaml': 'restore modifier',
}
# Pod rendered by a chart, absent from Git: its labels, for the Velero selectors.
CHART_PODS = {
    ('immich', 'redis-data-immich-redis-master-0'): {
        'app.kubernetes.io/instance': 'immich-redis', 'app.kubernetes.io/name': 'redis'},
    # Pods created by CNPG.
    **{(namespace, f'{name}-1'): {'cnpg.io/cluster': name} for namespace, name in NEVER_CLUSTERS},
}
# A manifest without any of these declares no volume.
VOLUME_WORDS = ('PersistentVolumeClaim', 'volumeClaimTemplates', 'postgresql.cnpg.io')
# Selection not declared as a PVC or CNPG Cluster manifest.
OUTSIDE = {
    ('wellness', 'sparkyfitness-server-backup'): 'external chart, label set on the PVC',
    ('wellness', 'sparkyfitness-server-uploads'): 'external chart, label set on the PVC',
}


# Numéro de la seule instance restante quand ce n'est pas -1 (PLT-1074). CNPG réutilise le
# premier numéro libre : à deux instances, les volumes sont de nouveau -1 et -2.
FIRST_SERIAL = {('wellness', 'sparkyfitness-db'): 2}


def cnpg_serials(namespace, name, n):
    """Instance numbers of the volumes a CNPG Cluster of n instances owns."""
    first = FIRST_SERIAL.get((namespace, name), 1) if n == 1 else 1
    return range(first, first + n)


def classes():
    rows = {}
    for line in (ROOT / 'docs/operations/backup-coverage-classes.tsv').read_text(encoding='utf-8').splitlines():
        if line and not line.startswith('#'):
            namespace, pvc, klass = line.split('\t')[:3]
            rows[(namespace, pvc)] = klass
    return rows


def selected(labels):
    return 'enabled' in (labels.get(GROUP), labels.get(WEEKLY), labels.get(JOB))


def oke_only(path):
    """The application of this manifest is deployed on OKE and not on homelab."""
    for parent in path.parents:
        if (parent / 'argocd-app.yaml').exists():
            return False
        if (parent / 'argocd-app.oracle-a1.yaml').exists():
            return True
        if parent == ROOT:
            break
    return False


def manifests():
    """(namespace or None, pvc, labels, archive) of every volume a manifest declares.

    `archive`: None on homelab (Longhorn); on OKE, whether CNPG archives the WAL.
    """
    for path in sorted((ROOT / 'k8s').rglob('*.yaml')):
        if 'oracle-a1' in path.parts or 'charts' in path.parts:
            continue  # Longhorn runs on homelab only
        text = path.read_text(encoding='utf-8')
        if not any(word in text for word in VOLUME_WORDS):
            continue
        out = subprocess.run(['yq', '-o=json', '-I=0', '.', str(path)],
                             check=True, capture_output=True, text=True).stdout
        oke = oke_only(path)
        for line in out.splitlines():
            doc = json.loads(line)
            if not isinstance(doc, dict):
                continue
            kind, meta, spec = doc.get('kind'), doc.get('metadata') or {}, doc.get('spec') or {}
            namespace = meta.get('namespace')
            archive = None
            if oke:
                archive = kind == 'Cluster' and any(
                    p.get('isWALArchiver') is True and p.get('enabled', True) for p in spec.get('plugins') or [])
            if kind == 'PersistentVolumeClaim' and spec:
                yield namespace, meta['name'], meta.get('labels') or {}, archive
            elif kind == 'Cluster' and spec.get('storage') \
                    and str(doc.get('apiVersion')).startswith('postgresql.cnpg.io/'):
                labels = (spec.get('inheritedMetadata') or {}).get('labels') or {}
                for i in cnpg_serials(namespace, meta['name'], spec.get('instances', 1)):  # un volume par instance
                    yield namespace, f"{meta['name']}-{i}", labels, archive
                    if spec.get('walStorage'):
                        yield namespace, f"{meta['name']}-{i}-wal", labels, archive
            elif kind == 'StatefulSet':
                for template in spec.get('volumeClaimTemplates') or []:
                    name = f"{template['metadata']['name']}-{meta['name']}-0"
                    yield namespace, name, template['metadata'].get('labels') or {}, archive


def homelab_app(path):
    """This manifest belongs to an application deployed on homelab."""
    for parent in path.parents:
        if (parent / 'argocd-app.yaml').exists():
            return True
        if (parent / 'argocd-app.oracle-a1.yaml').exists() or parent == ROOT:
            break
    return False


def borrowed():
    """(kustomization, reference) of each homelab inclusion of an OKE folder.

    OKE folder: clusters/oracle-a1, skipped by manifests(), or volumes of an application marked OKE,
    checked as OKE only. Either way the homelab volume would escape the check.
    """
    k8s = ROOT / 'k8s'
    for path in sorted([*k8s.rglob('kustomization.yaml'), *k8s.rglob('kustomization.yml')]):
        if {'oracle-a1', 'charts'} & set(path.parts) or oke_only(path):
            continue
        out = subprocess.run(['yq', '((.resources // []) + (.components // []) + (.bases // []))[]', str(path)],
                             check=True, capture_output=True, text=True).stdout
        for ref in out.splitlines():
            if '://' in ref:
                continue
            target = (path.parent / ref).resolve()
            files = [target] if target.is_file() else target.rglob('*.y*ml')
            # Outside an application, a kustomization only groups applications: it deploys nothing.
            if 'oracle-a1' in target.parts or homelab_app(path) and any(
                    oke_only(f) and any(word in f.read_text(encoding='utf-8') for word in VOLUME_WORDS) for f in files):
                yield path.relative_to(ROOT), ref


def declared():
    """{(namespace or None, pvc)} selected for backup by a manifest."""
    return {(namespace, pvc) for namespace, pvc, labels, _ in manifests()
            if labels.get(SOURCE) == 'enabled' and selected(labels)}


def coverage_module():
    """scripts/backup-coverage-static.py: one reading of the Velero selection rules."""
    path = ROOT / 'scripts/backup-coverage-static.py'
    spec = importlib.util.spec_from_file_location('backup_coverage_static', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def homelab_docs():
    """Every raw homelab manifest that takes part in a backup selection."""
    words = ('persistentVolumeClaim:', 'volumeClaimTemplates:', 'PersistentVolumeClaim', 'velero.io/v1',
             'RecurringJob', 'StorageClass', 'polyfin', 'bookorbit')
    stream, paths = [], []
    for path in sorted((ROOT / 'k8s').rglob('*.yaml')):
        if {'oracle-a1', 'charts'} & set(path.parts) or oke_only(path):
            continue
        text = path.read_text(encoding='utf-8')
        if any(word in text for word in words):
            stream.append(f'manifest_index: {len(paths)}\n---\n{text}\n')
            paths.append(path)
    # One yq for all: a marker document before each manifest keeps its path.
    out = subprocess.run(['yq', '-o=json', '-I=0', '.'], input='---\n'.join(stream),
                         check=True, capture_output=True, text=True).stdout
    path = None
    for line in out.splitlines():
        doc = json.loads(line)
        if isinstance(doc, dict) and 'manifest_index' in doc:
            path = paths[doc['manifest_index']]
        elif isinstance(doc, dict) and isinstance(doc.get('metadata'), dict):
            if not doc['metadata'].get('namespace'):
                doc['metadata']['namespace'] = kustomize_namespace(path)
            yield doc


def kustomize_namespace(path):
    """Namespace set by the nearest kustomization of this manifest, else `default`."""
    for parent in path.parents:
        kustomization = parent / 'kustomization.yaml'
        if kustomization.exists():
            for line in kustomization.read_text(encoding='utf-8').splitlines():
                if line.startswith('namespace:'):
                    return line.split(':', 1)[1].split('#')[0].strip().strip('"\'')
        if parent == ROOT:
            break
    return 'default'


def unread_forms():
    """(path, form) of each backup setting written where check_never() does not read it."""
    for path in sorted((ROOT / 'k8s').rglob('*')):
        if path.suffix not in ('.yaml', '.yml', '.json') or not path.is_file():
            continue
        if {'oracle-a1', 'charts'} & set(path.parts) or oke_only(path):
            continue
        name = str(path.relative_to(ROOT))
        text = re.sub(r'(?m)^\s*#.*$', '', path.read_text(encoding='utf-8'))
        if name.startswith('k8s/infrastructure/controllers/velero/') and re.search(r'(?m)^\s*schedules:', text):
            yield name, 'schedules of the Velero chart'
        if name in UNREAD:
            continue
        for doc in re.split(r'(?m)^---.*$', text):
            kind = re.search(r'(?m)^kind: *["\']?(\w+)', doc)
            kind = kind.group(1) if kind else 'no kind'
            if NEVER_APPS.search(name + doc) and CNPG_BACKUP.search(doc) and (
                    path.suffix != '.yaml' or kind in ('List', 'Kustomization', 'no kind')):
                yield name, f'database backup of Polyfin or BookOrbit, {kind}'
            if not BACKUP_WORDS.search(doc):
                continue
            if path.suffix != '.yaml':
                yield name, path.suffix
            elif kind not in READ_KINDS | MENTION_KINDS:
                yield name, kind
            elif kind == 'PersistentVolumeClaim' and not re.search(r'(?m)^spec:', doc):
                yield name, 'partial PersistentVolumeClaim'
            elif 'ephemeral:' in doc and 'recurring-job' in doc:
                yield name, 'label of an ephemeral volume'


def never_namespace(namespace):
    return any(namespace == name or str(namespace).startswith(name + '-') for name in NEVER_NAMESPACES)


def check_never_apps(docs, errors):
    """Polyfin and BookOrbit: no database archive, no backup object, no job that reads their data."""
    for doc in docs:
        kind, meta, spec = doc.get('kind'), doc['metadata'], doc.get('spec') or {}
        api, text = str(doc.get('apiVersion')), json.dumps(doc)
        name = f"{kind}/{meta.get('name')}"
        cluster = (meta['namespace'], str((spec.get('cluster') or {}).get('name')))
        if kind == 'Cluster' and (meta['namespace'], meta.get('name')) in NEVER_CLUSTERS:
            if spec.get('plugins') or spec.get('backup'):
                errors.append(f'{name}: WAL archive or backup of a database that is never backed up (PLT-1099)')
            if 'backup.velero.io' in json.dumps(spec.get('inheritedMetadata')):
                errors.append(f'{name}: Velero annotation on a database that is never backed up (PLT-1099)')
        elif kind in ('ScheduledBackup', 'Backup') and api.startswith('postgresql.cnpg.io/') and cluster in NEVER_CLUSTERS:
            errors.append(f'{name}: copies a database that is never backed up (PLT-1099)')
        elif kind == 'ObjectStore' and (meta['namespace'], meta.get('name')) == BOOKORBIT_STORE:
            pass  # D-2027-01-01-02 : archive de la base BookOrbit seule.
        elif kind == 'ObjectStore' and meta['namespace'] == 'media' and NEVER_APPS.search(text):
            errors.append(f'{name}: backup store of an application that is never backed up (PLT-1099)')
        elif kind in ('Job', 'CronJob', 'VolumeSnapshot') and meta['namespace'] == 'media' and NEVER_DATA.search(text) \
                and not (kind in ('Job', 'CronJob') and meta.get('name') in KEY_TASKS and not COPY_WORDS.search(text) and not re.search(KEY_TASKS[meta.get('name')], text, re.I)):
            errors.append(f'{name}: reads data that is never backed up (PLT-1099)')


def check_never(rows, errors):
    """No implicit selection, and no rebuildable volume copied by Longhorn or Velero.

    Returns the labels that select a Longhorn backup job.
    """
    docs = list(homelab_docs())
    check_never_apps(docs, errors)
    for path, form in unread_forms():
        errors.append(f'{path}: backup setting in a form this check does not read ({form})')
    never = {key for key, klass in rows.items() if klass == 'REBUILDABLE'} - set(VELERO_KEPT) | NEVER
    for key in sorted(set(VELERO_KEPT) & NEVER):
        errors.append(f'{"/".join(key)}: in both NEVER and VELERO_KEPT')
    for (namespace, pvc), klass in sorted(rows.items()):
        if klass in KEEP and (never_namespace(namespace) or (namespace, pvc) in NEVER):
            errors.append(f'{namespace}/{pvc}: {klass}, but this volume is never backed up (PLT-1099)')
    # Longhorn: the class of a new volume or the implicit `default` group must not select a backup job.
    jobs = [d for d in docs if d.get('kind') == 'RecurringJob'
            and str((d.get('spec') or {}).get('task')).startswith('backup')]
    groups = {group for job in jobs for group in job['spec'].get('groups') or []}
    names = {job['metadata']['name'] for job in jobs}
    if 'default' in groups:
        errors.append('RecurringJob: a backup job selects the implicit `default` group')
    if not jobs:
        errors.append('no Longhorn backup RecurringJob in Git: nothing was checked')
    # Every job and every group, not only the two of today.
    chosen = {f'recurring-job.longhorn.io/{name}' for name in names} \
        | {f'recurring-job-group.longhorn.io/{group}' for group in groups}
    for namespace, pvc, labels, archive in manifests():
        used = sorted(label for label in chosen if labels.get(label) == 'enabled')  # the only value Longhorn selects
        if archive is None and used and not any(
                name == pvc and namespace in (ns, None) and klass in KEEP and not never_namespace(ns)
                and (ns, name) not in NEVER for (ns, name), klass in rows.items()):
            errors.append(f"{namespace or '?'}/{pvc}: not kept, but labelled for a Longhorn backup ({', '.join(used)})")
    for doc in docs:
        if doc.get('kind') != 'StorageClass':
            continue
        selector = (doc.get('parameters') or {}).get('recurringJobSelector')
        for item in json.loads(selector) if selector else []:
            if item.get('name') in (groups if item.get('isGroup') else names):
                errors.append(f"StorageClass/{doc['metadata']['name']}: selects the backup job or group {item['name']}")
    # Velero: explicit namespaces only, and none of the volumes above in a copied pod.
    schedules = [d for d in docs if d.get('kind') in ('Schedule', 'Backup')
                 and str(d.get('apiVersion')).startswith('velero.io/')]
    if not schedules:
        errors.append('no Velero Schedule in Git: nothing was checked')
        return chosen
    for doc in schedules:
        kind, name, spec = doc['kind'], doc['metadata']['name'], doc.get('spec') or {}
        template = spec if kind == 'Backup' else spec.get('template') or {}
        included = template.get('includedNamespaces') or ['*']
        # Velero also expands `?` and `[abc]`: a plain name only.
        if not all(re.fullmatch(r'[a-z0-9-]+', namespace) for namespace in included):
            errors.append(f'{kind}/{name}: includedNamespaces must name each namespace')
        for namespace in sorted(filter(never_namespace, included)):
            errors.append(f'{kind}/{name}: namespace {namespace} is never backed up (PLT-1099)')
        # A one-off Backup, a paused Schedule, another storage location or namespace: still a copy to refuse.
        doc['kind'], doc['metadata']['namespace'] = 'Schedule', 'velero'
        doc['spec'] = {'template': {**template, 'storageLocation': 'r2'}}
    cov = coverage_module()
    pvcs, pods, templates, *_ = cov.collect({'git': docs}, [])
    pods += [{'ns': namespace, 'labels': labels, 'ann': {}, 'vols': [('data', pvc)]}
             for (namespace, pvc), labels in CHART_PODS.items()]
    for pod in pods:
        pod['replicas'] = 1  # a stopped workload may start again
    covered = {namespace for template in templates for namespace in template.get('includedNamespaces') or []}
    for namespace, pvc in sorted(never):
        volume = pvcs.get((namespace, pvc))
        if namespace not in covered:
            continue
        if not volume or not any(p['ns'] == namespace and pvc in [c for _, c in p['vols']] for p in pods):
            errors.append(f'{namespace}/{pvc}: no pod of Git mounts it, its Velero exclusion cannot be checked')
            continue
        # The label of the PVC does not stop the file copy of a pod volume: the pod must exclude it.
        hits, _ = cov.velero_cover({**volume, 'labels': {}}, pods, templates)
        if hits:
            errors.append(f"{namespace}/{pvc}: rebuildable, but copied by Velero ({', '.join(hits)})")
    return chosen


def classified(rows, namespace, pvc):
    return any(name == pvc and namespace in (ns, None) for ns, name in rows)


def check_live(rows, items, errors, oke, job_labels):
    live = {}
    for volume in items:
        status = volume.get('status', {}).get('kubernetesStatus', {})
        if status.get('pvcName') and not status.get('lastPVCRefAt'):
            key = (status['namespace'], status['pvcName'])
            live[key] = any(volume['metadata'].get('labels', {}).get(label) == 'enabled' for label in job_labels)
    if not live:
        errors.append('no bound volume in the input: nothing was checked')
        return
    for key, chosen in sorted(live.items()):
        name, klass = '/'.join(key), rows.get(key)
        if klass is None and not key[0].startswith(DYNAMIC):
            errors.append(f'{name}: live volume without a data class')
        if klass == 'PLANNED':
            errors.append(f'{name}: now deployed, give it a real data class')
        if klass in KEEP and not chosen:
            errors.append(f'{name}: live volume NOT selected (would lose its backup)')
        if chosen and klass not in KEEP:
            errors.append(f'{name}: live volume selected without a kept class')
    for key, klass in sorted(rows.items()):
        if klass in KEEP and key not in live and key not in oke:  # homelab volumes only
            errors.append(f'{key[0]}/{key[1]}: {klass} but no live volume')
    print(f'live selected={sum(live.values())} excluded={len(live) - sum(live.values())}')


def main():
    rows, found, errors = classes(), declared(), []
    oke = {(ns, pvc): archive for ns, pvc, _, archive in manifests() if archive is not None}
    homelab = {(ns, pvc) for ns, pvc, _, archive in manifests() if archive is None} | set(OUTSIDE)
    # Une cle OKE masquerait le volume homelab de meme nom : echec, pas de priorite a l'un.
    for namespace, pvc in sorted(oke, key=str):
        if (namespace, pvc) in homelab or (None, pvc) in homelab:
            errors.append(f'{namespace}/{pvc}: declared on both homelab and OKE')
    for path, ref in borrowed():
        errors.append(f'{path}: includes {ref}, a folder this check skips on homelab')
    for (namespace, pvc), klass in sorted(rows.items()):
        in_git = (namespace, pvc) in found or (None, pvc) in found
        if (namespace, pvc) in oke:
            if klass in KEEP and not oke[(namespace, pvc)]:
                errors.append(f'{namespace}/{pvc}: {klass} on OKE without a CNPG WAL archive')
            if in_git:
                errors.append(f'{namespace}/{pvc}: selected for Longhorn backup, but OKE has no Longhorn')
            continue
        if klass in KEEP and not in_git and (namespace, pvc) not in OUTSIDE:
            errors.append(f'{namespace}/{pvc}: {klass} but not selected for Longhorn backup')
        if klass not in KEEP and in_git:
            errors.append(f'{namespace}/{pvc}: {klass} but selected for Longhorn backup')
    for namespace, pvc in sorted({(ns, pvc) for ns, pvc, _, _ in manifests()}, key=str):
        if not classified(rows, namespace, pvc):
            errors.append(f'{namespace}/{pvc}: declared volume without a data class')
    chosen = check_never(rows, errors)
    if sys.argv[1:2] == ['--volumes']:
        source = sys.stdin if sys.argv[2] == '-' else open(sys.argv[2], encoding='utf-8')
        try:
            items = json.load(source)['items']
        except (ValueError, KeyError, TypeError):
            items = []
        check_live(rows, items, errors, oke, chosen)
    for error in errors:
        print(error, file=sys.stderr)
    print('BACKUP_OFFSITE_CONTRACT=' + ('FAIL' if errors else 'PASS'))
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
