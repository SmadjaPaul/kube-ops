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
# Namespaces whose volume names are generated and never backed up.
DYNAMIC = ('optio', 'arc-runners', 'pr-')
# A manifest without any of these declares no volume.
VOLUME_WORDS = ('PersistentVolumeClaim', 'volumeClaimTemplates', 'postgresql.cnpg.io')
# Selection not declared as a PVC or CNPG Cluster manifest.
OUTSIDE = {
    ('librechat', 'librechat-librechat-images'): 'external chart, label set on the PVC',
    ('librechat', 'librechat-mongodb'): 'external chart, label set on the PVC',
    ('wellness', 'sparkyfitness-server-backup'): 'external chart, label set on the PVC',
    ('wellness', 'sparkyfitness-server-uploads'): 'external chart, label set on the PVC',
    ('hermes-t-6e91c2a8', 'hermes-data'): 'declared by the Hermes ApplicationSet',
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
    return labels.get(GROUP) == 'enabled' or labels.get(JOB) == 'enabled'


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


def classified(rows, namespace, pvc):
    return any(name == pvc and namespace in (ns, None) for ns, name in rows)


def check_live(rows, items, errors, oke):
    live = {}
    for volume in items:
        status = volume.get('status', {}).get('kubernetesStatus', {})
        if status.get('pvcName') and not status.get('lastPVCRefAt'):
            key = (status['namespace'], status['pvcName'])
            live[key] = selected(volume['metadata'].get('labels') or {})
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
    if sys.argv[1:2] == ['--volumes']:
        source = sys.stdin if sys.argv[2] == '-' else open(sys.argv[2], encoding='utf-8')
        try:
            items = json.load(source)['items']
        except (ValueError, KeyError, TypeError):
            items = []
        check_live(rows, items, errors, oke)
    for error in errors:
        print(error, file=sys.stderr)
    print('BACKUP_OFFSITE_CONTRACT=' + ('FAIL' if errors else 'PASS'))
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
