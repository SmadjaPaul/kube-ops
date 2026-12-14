#!/usr/bin/env bash
# PLT-661 contract: retention policy of the Optio agent volumes.
#
# The question the ticket asks: can the Delete retention erase the work of a
# `needs_attention` task? Upstream settles it (github.com/jonwiggins/optio, tag v0.26.4):
#   - apps/api/src/services/agent-pod-pool.ts:366-388 (`idlePods`): a repo pod is idle
#     unless a task bound to it has `recovery_required` or `worktree_state='preserved'`
#     (the predicate is at lines 379-382). A task `needs_attention` is NOT a protection.
#   - apps/api/src/services/repo-pool-service.ts:1081-1206 (`cleanupIdleRepoPods`):
#     line 1141 `deleteStatefulSet`, line 1143 `scale`; the idle delay is
#     `OPTIO_REPO_POD_IDLE_MS` (line 101, 10 min by default).
#   - apps/api/src/services/k8s-workload-service.ts:272-275 (`deleteStatefulSet`):
#     upstream expects the PVCs to survive ("they persist for reuse").
# So Optio CAN delete the StatefulSet of a repo while a task is `needs_attention`
# (the PLT-516 janitor releases such a task after 2 h), and `whenDeleted: Delete`
# then erased the `workspace` volume of the repo, which holds the worktrees
# (/workspace/tasks/<taskId>) and the unpushed work of the task.
#
# Contract checked on the manifest (static, no cluster access):
#   - the policy retains both volumes: whenDeleted: Retain and whenScaled: Retain;
#   - the binding still selects the namespace optio and the label managed-by: optio;
#   - failurePolicy stays Ignore (the policy never blocks Optio);
#   - the comment cites the upstream code that settles the question (tag v0.26.4).
#
# Static: manifest reading only, no cluster access. The broken copies must be refused.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
policy="$repo_root/k8s/infrastructure/security/optio-agents/volume-retention.yaml"

command -v yq >/dev/null 2>&1 || { echo 'OPTIO_VOLUME_RETENTION=BLOCKED missing_tool=yq' >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo 'OPTIO_VOLUME_RETENTION=BLOCKED missing_tool=jq' >&2; exit 2; }

work="$(mktemp -d "${TMPDIR:-/tmp}/optio-volume-retention-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

json_of() { # <fichier yaml> -> tableau JSON sur stdout
  yq -o=json -I=0 '.' "$1" | jq -s '.'
}

# The volumes are retained: neither the deletion nor the scale-down of the
# StatefulSet may take the `home` and `workspace` volumes with it.
check_retention() { # <json>
  jq -e '
    ([.[] | select(.kind == "MutatingAdmissionPolicy"
      and .metadata.name == "optio-agent-volume-retention")] | length == 1)
    and
    ([.[] | select(.kind == "MutatingAdmissionPolicy"
      and .metadata.name == "optio-agent-volume-retention")
      | .spec.failurePolicy] == ["Ignore"])
    and
    ([.[] | select(.kind == "MutatingAdmissionPolicy"
      and .metadata.name == "optio-agent-volume-retention")
      | .spec.mutations[0].applyConfiguration.expression]
      | map(contains("whenDeleted: \"Retain\"") and contains("whenScaled: \"Retain\""))
      | all)
  ' "$1" >/dev/null 2>&1
}

# The binding still covers the agent StatefulSets of the namespace optio.
check_binding() { # <json>
  jq -e '
    ([.[] | select(.kind == "MutatingAdmissionPolicyBinding"
      and .metadata.name == "optio-agent-volume-retention")] | length == 1)
    and
    ([.[] | select(.kind == "MutatingAdmissionPolicyBinding"
      and .metadata.name == "optio-agent-volume-retention")
      | (.spec.policyName == "optio-agent-volume-retention"
        and .spec.matchResources.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "optio"
        and .spec.matchResources.objectSelector.matchLabels["managed-by"] == "optio")] | all)
  ' "$1" >/dev/null 2>&1
}

# The hypothesis is written down: the comment cites the upstream code that
# settles the question (file, line, tag).
check_citation() { # <fichier>
  local comment
  comment="$(sed -n 's/^#//p' "$1")"
  local ref
  for ref in 'v0.26.4' 'repo-pool-service.ts' 'agent-pod-pool.ts' 'k8s-workload-service.ts'; do
    case "$comment" in
      *"$ref"*) ;;
      *) return 1 ;;
    esac
  done
}

json_of "$policy" >"$work/policy.json"

check_retention "$work/policy.json" ||
  { echo 'OPTIO_VOLUME_RETENTION=FAIL the policy does not retain the volumes (whenDeleted/whenScaled must be Retain)' >&2; exit 1; }
check_binding "$work/policy.json" ||
  { echo 'OPTIO_VOLUME_RETENTION=FAIL the binding does not select the namespace optio and the label managed-by=optio' >&2; exit 1; }
check_citation "$policy" ||
  { echo 'OPTIO_VOLUME_RETENTION=FAIL the comment does not cite the upstream code (tag v0.26.4) that settles the question' >&2; exit 1; }

# --- negative cases: every broken copy must be refused ---------------------------

sed 's/whenScaled: "Retain"/whenScaled: "Delete"/' "$policy" >"$work/bad-scaled.yaml"
sed 's/whenDeleted: "Retain"/whenDeleted: "Delete"/' "$policy" >"$work/bad-deleted.yaml"
sed 's/kubernetes.io\/metadata.name: optio/kubernetes.io\/metadata.name: default/' "$policy" >"$work/bad-namespace.yaml"
sed 's/managed-by: optio/managed-by: other/' "$policy" >"$work/bad-label.yaml"

for fixture in bad-scaled bad-deleted bad-namespace bad-label; do
  json_of "$work/$fixture.yaml" >"$work/$fixture.json"
done

check_retention "$work/bad-scaled.json" &&
  { echo 'OPTIO_VOLUME_RETENTION=FAIL self-test: a policy deleting the volumes on scale-down was accepted' >&2; exit 1; }
check_retention "$work/bad-deleted.json" &&
  { echo 'OPTIO_VOLUME_RETENTION=FAIL self-test: a policy deleting the volumes with the StatefulSet was accepted' >&2; exit 1; }
check_binding "$work/bad-namespace.json" &&
  { echo 'OPTIO_VOLUME_RETENTION=FAIL self-test: a binding on another namespace was accepted' >&2; exit 1; }
check_binding "$work/bad-label.json" &&
  { echo 'OPTIO_VOLUME_RETENTION=FAIL self-test: a binding on another label was accepted' >&2; exit 1; }

# Refuse an absent or duplicate binding: jq all on an empty array is true.
jq 'map(select(.kind != "MutatingAdmissionPolicyBinding"))' "$work/policy.json" >"$work/missing-binding.json"
jq '. + [.[] | select(.kind == "MutatingAdmissionPolicyBinding")]' "$work/policy.json" >"$work/duplicate-binding.json"
for fixture in missing-binding duplicate-binding; do
  check_binding "$work/$fixture.json" &&
    { echo "OPTIO_VOLUME_RETENTION=FAIL self-test: $fixture was accepted" >&2; exit 1; }
done

echo 'OPTIO_VOLUME_RETENTION=PASS'
