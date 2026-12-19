#!/usr/bin/env -S just --justfile
set positional-arguments
set quiet
set script-interpreter := ['bash', '-euo', 'pipefail']
set shell := ['bash', '-euo', 'pipefail', '-c']

[private]
default:
    @just --list

[doc('Run deterministic clusterless V1 + backup validation')]
check:
    @python3 -c 'import yaml' 2>/dev/null || { echo 'CHECK=BLOCKED missing_python_module=yaml : voir docs/runbooks/agent-tooling-notes.md (PyYAML)' >&2; exit 2; }
    npm run check:local

[doc('Validate canonical operator Kubernetes access; auto-bootstrap from Doppler, never from ~/.kube')]
kube-access-check:
    bash -c 'source scripts/lib/kube-preflight.sh; require_kube_access'

[doc('Test one app on the 7 golden paths: just app-test APP NAMESPACE [--phase static|runtime|all] [--cluster homelab] [--chaos]')]
app-test APP NAMESPACE *ARGS:
    bash scripts/app-test.sh "{{APP}}" "{{NAMESPACE}}" {{ARGS}}

[doc('Post-merge PASS/FAIL for one app on one cluster (homelab|oracle-a1) from Grafana Cloud, no cluster access')]
verify-delivery CLUSTER APP *ARGS:
    bash scripts/verify-delivery.sh "{{CLUSTER}}" "{{APP}}" {{ARGS}}

[doc('Bootstrap the OKE Argo CD once (needs a kubeconfig from Paul); ARGS: --kubeconfig FILE [--context NAME] [--dry-run]')]
oke-bootstrap *ARGS:
    bash scripts/oke-bootstrap.sh {{ARGS}}

[doc('Post-merge verification of one merge commit: Argo revision, app-test runtime, revert decision (PLT-390); ARGS: --dry-run, --cluster, SHA')]
post-merge-verify *ARGS:
    bash scripts/post-merge-verify.sh {{ARGS}}
