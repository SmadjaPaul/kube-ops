#!/usr/bin/env bash
# PLT-683 : tests hors réseau de l'admission des Jobs de revue (factory-review-job-guard). Le Job admis est
# le dernier rendu de review-job-render.sh (script retiré), avec l'image de pi-release.json ; toute variante
# doit être refusée.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
for tool in jq yq kyverno; do
  command -v "$tool" >/dev/null || { echo "OPTIO_REVIEW_JOB=BLOCKED reason=${tool}_required"; exit 2; }
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_REVIEW_JOB=FAIL $*" >&2; exit 1; }
cases=0
for list in check-bash-tests.list check-bash-tests-ci.list; do
  grep -qx 'tests/harness/optio-review-job-test.sh' "$repo_root/scripts/$list" || fail "reason=not_listed list=$list"
done
image=$(jq -r '.pi.image' "$repo_root/scripts/optio/pi-release.json")

vap="$repo_root/k8s/infrastructure/security/optio-agents/review-job-admission.yaml"
yq 'select(.kind == "ValidatingAdmissionPolicy")' "$vap" >"$tmp/vap.yaml"
yq -o=json 'select(.kind == "ValidatingAdmissionPolicyBinding")' "$vap" | jq -e '.spec == {policyName: "factory-review-job-guard",
  validationActions: ["Deny"], matchResources: {namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": "factory-review"}}}}' \
  >/dev/null || fail "case=admission-binding"
yq -e '.spec.failurePolicy == "Fail"' "$tmp/vap.yaml" >/dev/null || fail "case=admission-fail-closed"
grep -qF "'$image'" "$tmp/vap.yaml" || fail "case=admission-image-not-pi-release"
cases=$((cases + 3))
jq --arg image "$image" '.spec.template.spec.containers[0].image = $image' >"$tmp/base.json" <<'JSON'
{
  "apiVersion": "batch/v1",
  "kind": "Job",
  "metadata": {
    "name": "review-7-111111111111-97a5667c",
    "namespace": "factory-review",
    "labels": {
      "app.kubernetes.io/name": "factory-review-job",
      "app.kubernetes.io/part-of": "factory-review",
      "factory.review/pr": "7",
      "factory.review/head": "1111111111111111111111111111111111111111"
    },
    "annotations": {
      "factory.review/repo": "smadjapaul/kube-ops",
      "factory.review/base": "2222222222222222222222222222222222222222",
      "factory.review/nonce": "0123456789abcdef0123456789abcdef",
      "factory.review/bundle-sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      "factory.review/merge-base": "2222222222222222222222222222222222222222"
    }
  },
  "spec": {
    "backoffLimit": 0,
    "activeDeadlineSeconds": 1200,
    "ttlSecondsAfterFinished": 86400,
    "template": {
      "metadata": {
        "labels": {
          "app.kubernetes.io/name": "factory-review-job",
          "app.kubernetes.io/part-of": "factory-review",
          "factory.review/pr": "7",
          "factory.review/head": "1111111111111111111111111111111111111111"
        }
      },
      "spec": {
        "restartPolicy": "Never",
        "serviceAccountName": "review-job",
        "automountServiceAccountToken": false,
        "imagePullSecrets": [
          {
            "name": "factory-review-ghcr-pull"
          }
        ],
        "enableServiceLinks": false,
        "hostNetwork": false,
        "hostPID": false,
        "hostIPC": false,
        "dnsConfig": {
          "options": [
            {
              "name": "ndots",
              "value": "1"
            }
          ]
        },
        "securityContext": {
          "runAsNonRoot": true,
          "runAsUser": 1001,
          "runAsGroup": 1001,
          "fsGroup": 1001,
          "fsGroupChangePolicy": "OnRootMismatch",
          "seccompProfile": {
            "type": "RuntimeDefault"
          }
        },
        "volumes": [
          {
            "name": "work",
            "configMap": {
              "name": "review-bundle-cccccccccccccccc",
              "defaultMode": 292,
              "optional": false
            }
          },
          {
            "name": "tmp",
            "emptyDir": {
              "sizeLimit": "512Mi"
            }
          }
        ],
        "containers": [
          {
            "name": "review",
            "image": "PI_IMAGE",
            "command": [
              "node",
              "/opt/harness/pi/review-job.mjs"
            ],
            "workingDir": "/work",
            "env": [
              {
                "name": "FACTORY_AGENT_NAME",
                "value": "pr-reviewer"
              },
              {
                "name": "FACTORY_TASK_ID",
                "value": "review-7-111111111111-97a5667c"
              },
              {
                "name": "FACTORY_MODEL_CAPABILITY",
                "value": "text/strong"
              },
              {
                "name": "FACTORY_SHELL_POLICY",
                "value": "forbidden"
              },
              {
                "name": "FACTORY_PROMPT_FILE",
                "value": "/work/task.md"
              },
              {
                "name": "FACTORY_REVIEW_DIFF",
                "value": "/work/pr.diff"
              },
              {
                "name": "FACTORY_TRUSTED_DIR",
                "value": "/work"
              },
              {
                "name": "AGENT_WORK_DIR",
                "value": "/work"
              },
              {
                "name": "FACTORY_BUNDLE_SHA256",
                "value": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
              },
              {
                "name": "FACTORY_REVIEW_MERGE_BASE",
                "value": "2222222222222222222222222222222222222222"
              },
              {
                "name": "AGENT_OUT_DIR",
                "value": "/tmp/agent-out"
              },
              {
                "name": "AGENTGATEWAY_URL",
                "value": "http://agentgateway.agentgateway.svc.cluster.local:4000"
              },
              {
                "name": "HOME",
                "value": "/tmp"
              },
              {
                "name": "AGENTGATEWAY_API_KEY",
                "valueFrom": {
                  "secretKeyRef": {
                    "name": "factory-review-llm",
                    "key": "FACTORY_REVIEW_AGENTGATEWAY_KEY"
                  }
                }
              }
            ],
            "securityContext": {
              "allowPrivilegeEscalation": false,
              "readOnlyRootFilesystem": true,
              "runAsNonRoot": true,
              "capabilities": {
                "drop": [
                  "ALL"
                ]
              },
              "seccompProfile": {
                "type": "RuntimeDefault"
              }
            },
            "resources": {
              "requests": {
                "cpu": "100m",
                "memory": "512Mi"
              },
              "limits": {
                "cpu": "1",
                "memory": "2Gi"
              }
            },
            "volumeMounts": [
              {
                "name": "work",
                "mountPath": "/work",
                "readOnly": true
              },
              {
                "name": "tmp",
                "mountPath": "/tmp"
              }
            ]
          }
        ]
      }
    }
  }
}
JSON
admit() { # admit <cas> <pass|fail> <filtre jq appliqué au rendu>
  jq "$3" "$tmp/base.json" >"$tmp/admit.json" || fail "case=$1 jq"
  kyverno apply "$tmp/vap.yaml" --resource "$tmp/admit.json" --remove-color >"$tmp/admit.log" 2>&1 || true
  local summary
  summary=$(grep -E '^pass: [0-9]+' "$tmp/admit.log" || true)
  case "$2" in
    pass) [[ $summary =~ ^pass:\ [1-9][0-9]*,\ fail:\ 0,\ warn:\ 0,\ error:\ 0, ]] ;;
    fail) [[ $summary =~ fail:\ [1-9][0-9]*,\ warn:\ 0,\ error:\ 0, ]] ;;
  esac || fail "case=$1 want=$2 got=$(tr '\n' ' ' <"$tmp/admit.log")"
  cases=$((cases + 1))
}
P='.spec.template.spec'
C='.spec.template.spec.containers[0]'
admit admission-render pass '.'
admit admission-image fail "$C.image = \"docker.io/library/alpine:3\""
admit admission-sidecar fail "$P.containers += [$P.containers[0] + {name: \"x\"}]"
admit admission-init fail "$P.initContainers = [$C]"
admit admission-command fail "$C.command = [\"sh\"]"
admit admission-pull-secret-absent fail "del($P.imagePullSecrets)"
admit admission-pull-secret-other fail "$P.imagePullSecrets = [{name: \"optio-ghcr-pull\"}]"
admit admission-pull-secret-extra fail "$P.imagePullSecrets += [{name: \"factory-review-llm\"}]"
admit admission-no-command fail "del($C.command)"
admit admission-args fail "$C.args = [\"x\"]"
admit admission-lifecycle fail "$C.lifecycle = {postStart: {exec: {command: [\"sh\"]}}}"
admit admission-probe fail "$C.livenessProbe = {exec: {command: [\"sh\"]}}"
admit admission-sa fail "$P.serviceAccountName = \"default\""
admit admission-no-sa fail "del($P.serviceAccountName)"
admit admission-token fail "$P.automountServiceAccountToken = true"
admit admission-token-absent fail "del($P.automountServiceAccountToken)"
admit admission-volume-secret fail "$P.volumes += [{name: \"s\", secret: {secretName: \"factory-review-llm\"}}]"
admit admission-volume-projected fail "$P.volumes += [{name: \"p\", projected: {sources: [{serviceAccountToken: {path: \"t\"}}]}}]"
admit admission-volume-configmap fail "$P.volumes[0].configMap.name = \"kube-root-ca.crt\""
admit admission-env-from fail "$C.envFrom = [{secretRef: {name: \"factory-review-llm\"}}]"
admit admission-env-other-secret fail "$C.env += [{name: \"X\", valueFrom: {secretKeyRef: {name: \"other\", key: \"FACTORY_REVIEW_AGENTGATEWAY_KEY\"}}}]"
admit admission-env-other-key fail "$C.env += [{name: \"X\", valueFrom: {secretKeyRef: {name: \"factory-review-llm\", key: \"other\"}}}]"
admit admission-env-configmap fail "$C.env += [{name: \"X\", valueFrom: {configMapKeyRef: {name: \"x\", key: \"y\"}}}]"
admit admission-env-field fail "$C.env += [{name: \"X\", valueFrom: {fieldRef: {fieldPath: \"metadata.name\"}}}]"
# Code libre avec la clé LLM : variable ajoutée, remplacée ou revalorisée.
E="$C.env"
set_env() { printf '(%s[] | select(.name == "%s") | .value) = "%s"' "$E" "$1" "$2"; }
admit admission-env-node-options fail "$E += [{name: \"NODE_OPTIONS\", value: \"--import=data:text/javascript,0\"}]"
admit admission-env-renamed fail "($E[] | select(.name == \"HOME\")) = {name: \"NODE_OPTIONS\", value: \"--import=data:text/javascript,0\"}"
admit admission-env-duplicate fail "$E += [{name: \"HOME\", value: \"/tmp\"}]"
admit admission-env-missing fail "del($E[] | select(.name == \"FACTORY_SHELL_POLICY\"))"
admit admission-env-absent fail "del($E)"
for name in FACTORY_AGENT_NAME FACTORY_TASK_ID FACTORY_MODEL_CAPABILITY FACTORY_SHELL_POLICY FACTORY_PROMPT_FILE \
  FACTORY_REVIEW_DIFF FACTORY_TRUSTED_DIR AGENT_WORK_DIR FACTORY_BUNDLE_SHA256 FACTORY_REVIEW_MERGE_BASE \
  AGENT_OUT_DIR AGENTGATEWAY_URL HOME AGENTGATEWAY_API_KEY; do
  admit "admission-env-value-$name" fail "$(set_env "$name" x)"
done
admit admission-env-key-literal fail "($E[] | select(.name == \"AGENTGATEWAY_API_KEY\")) = {name: \"AGENTGATEWAY_API_KEY\", value: \"x\"}"
admit admission-env-secret-other-name fail "($E[] | select(.name == \"HOME\")) = {name: \"HOME\", valueFrom: {secretKeyRef: {name: \"factory-review-llm\", key: \"FACTORY_REVIEW_AGENTGATEWAY_KEY\"}}}"
# Code libre par un montage : le paquet (ou tout volume) sur le code de l'image.
M="$C.volumeMounts"
admit admission-mount-over-code fail "$M += [{name: \"work\", mountPath: \"/opt/harness/pi\"}]"
admit admission-mount-moved fail "$M[0].mountPath = \"/opt/harness/pi\""
admit admission-mount-tmp-moved fail "$M[1].mountPath = \"/opt/harness/pi\""
admit admission-mount-writable fail "$M[0].readOnly = false"
admit admission-mount-subpath fail "$M[0].subPath = \"task.md\""
admit admission-mount-subpath-expr fail "$M[1].subPathExpr = \"x\""
admit admission-mount-propagation fail "$M[1].mountPropagation = \"HostToContainer\""
admit admission-mount-swapped fail "$M[0].name = \"tmp\" | $M[1].name = \"work\""
admit admission-volume-extra fail "$P.volumes += [{name: \"x\", configMap: {name: \"review-bundle-0000000000000000\"}}]"
admit admission-volume-items fail "$P.volumes[0].configMap.items = [{key: \"task.md\", path: \"review-job.mjs\"}]"
admit admission-volume-work-emptydir fail "$P.volumes[0] = {name: \"work\", emptyDir: {}}"
admit admission-volume-tmp-configmap fail "$P.volumes[1] = {name: \"tmp\", configMap: {name: \"review-bundle-0000000000000000\"}}"
admit admission-volume-absent fail "del($P.volumes)"
admit admission-working-dir fail "$C.workingDir = \"/tmp\""
admit admission-volume-devices fail "$C.volumeDevices = [{name: \"tmp\", devicePath: \"/dev/x\"}]"
admit admission-node-name fail "$P.nodeName = \"x\""
admit admission-tolerations fail "$P.tolerations = [{operator: \"Exists\"}]"

echo "OPTIO_REVIEW_JOB=PASS cases=$cases"
