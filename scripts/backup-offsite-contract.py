#!/usr/bin/env python3
"""PLT-264: Longhorn R2 backups are opt-in and must match the data classes.

Without argument: Git only (CI). With `--volumes FILE|-`: also reads
`kubectl get volumes.longhorn.io -n longhorn-system -o json` (read only) and
fails if a bound IRREPLACEABLE or USEFUL volume is not selected.
"""
import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
KEEP = {'IRREPLACEABLE', 'USEFUL'}
GROUP = 'recurring-job-group.longhorn.io/offsite'
JOB = 'recurring-job.longhorn.io/persistent-offsite-backup'
SOURCE = 'recurring-job.longhorn.io/source'
# Selection not declared as a PVC or CNPG Cluster manifest.
OUTSIDE = {
    ('librechat', 'librechat-librechat-images'): 'external chart, label set on the PVC',
    ('librechat', 'librechat-mongodb'): 'external chart, label set on the PVC',
    ('wellness', 'sparkyfitness-server-backup'): 'external chart, label set on the PVC',
    ('wellness', 'sparkyfitness-server-uploads'): 'external chart, label set on the PVC',
    ('hermes-t-6e91c2a8', 'hermes-data'): 'declared by the Hermes ApplicationSet',
}


def classes():
    rows = {}
    for line in (ROOT / 'docs/operations/backup-coverage-classes.tsv').read_text().splitlines():
        if line and not line.startswith('#'):
            namespace, pvc, klass = line.split('\t')[:3]
            rows[(namespace, pvc)] = klass
    return rows


def selected(labels):
    return labels.get(GROUP) == 'enabled' or labels.get(JOB) == 'enabled'


def declared():
    """{(namespace or None, pvc)} selected for backup by a manifest."""
    found = set()
    for path in sorted((ROOT / 'k8s').rglob('*.yaml')):
        if 'oracle-a1' in path.parts or 'charts' in path.parts:
            continue  # Longhorn runs on homelab only
        text = path.read_text()
        if GROUP not in text and JOB not in text:
            continue
        out = subprocess.run(['yq', '-o=json', '-I=0', '.', str(path)],
                             check=True, capture_output=True, text=True).stdout
        for line in out.splitlines():
            doc = json.loads(line)
            if not isinstance(doc, dict):
                continue
            meta, spec = doc.get('metadata') or {}, doc.get('spec') or {}
            if doc.get('kind') == 'PersistentVolumeClaim':
                labels, names = meta.get('labels') or {}, [meta['name']]
            elif doc.get('kind') == 'Cluster' and str(doc.get('apiVersion')).startswith('postgresql.cnpg.io/'):
                labels = (spec.get('inheritedMetadata') or {}).get('labels') or {}
                names = [meta['name'] + '-1']
                if spec.get('walStorage'):
                    names.append(meta['name'] + '-1-wal')
            else:
                continue
            if labels.get(SOURCE) == 'enabled' and selected(labels):
                found.update((meta.get('namespace'), name) for name in names)
    return found


def main():
    rows, found, errors = classes(), declared(), []
    for (namespace, pvc), klass in sorted(rows.items()):
        in_git = (namespace, pvc) in found or (None, pvc) in found
        if klass in KEEP and not in_git and (namespace, pvc) not in OUTSIDE:
            errors.append(f'{namespace}/{pvc}: {klass} but not selected for Longhorn backup')
        if klass not in KEEP and in_git:
            errors.append(f'{namespace}/{pvc}: {klass} but selected for Longhorn backup')
    for namespace, pvc in sorted(found, key=str):
        if not any(name == pvc and namespace in (ns, None) for ns, name in rows):
            errors.append(f'{namespace}/{pvc}: selected but has no data class')
    if sys.argv[1:2] == ['--volumes']:
        source = sys.stdin if sys.argv[2] == '-' else open(sys.argv[2], encoding='utf-8')
        live = {}
        for volume in json.load(source)['items']:
            status = volume.get('status', {}).get('kubernetesStatus', {})
            if status.get('pvcName') and not status.get('lastPVCRefAt'):
                key = (status['namespace'], status['pvcName'])
                live[key] = selected(volume['metadata'].get('labels') or {})
        for key, chosen in sorted(live.items()):
            if rows.get(key) in KEEP and not chosen:
                errors.append(f'{key[0]}/{key[1]}: live volume NOT selected (would lose its backup)')
            if chosen and rows.get(key) not in KEEP:
                errors.append(f'{key[0]}/{key[1]}: live volume selected without a kept class')
        print(f'live selected={sum(live.values())} excluded={len(live) - sum(live.values())}')
    for error in errors:
        print(error, file=sys.stderr)
    print('BACKUP_OFFSITE_CONTRACT=' + ('FAIL' if errors else 'PASS'))
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
