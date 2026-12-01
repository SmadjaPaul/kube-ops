#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/runtime-smoke-harness.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/artifacts"

cat >"$tmp/routes.json" <<'JSON'
{
  "items": [
    {
      "metadata": {
        "namespace": "smoke",
        "name": "active-healthy",
        "ownerReferences": [
          {
            "apiVersion": "openclaw.rocks/v1alpha1",
            "kind": "OpenClawInstance",
            "uid": "active-healthy"
          }
        ]
      },
      "spec": {
        "parentRefs": [
          {
            "name": "internal"
          }
        ],
        "hostnames": [
          "active-healthy.example.test"
        ],
        "rules": [
          {
            "backendRefs": [
              {
                "name": "active-healthy"
              }
            ]
          }
        ]
      },
      "status": {
        "parents": [
          {
            "parentRef": {
              "name": "internal"
            },
            "conditions": [
              {
                "type": "Accepted",
                "status": "True"
              },
              {
                "type": "ResolvedRefs",
                "status": "True"
              }
            ]
          }
        ]
      }
    },
    {
      "metadata": {
        "namespace": "smoke",
        "name": "active-no-endpoint",
        "ownerReferences": [
          {
            "apiVersion": "openclaw.rocks/v1alpha1",
            "kind": "OpenClawInstance",
            "uid": "active-no-endpoint"
          }
        ]
      },
      "spec": {
        "parentRefs": [
          {
            "name": "internal"
          }
        ],
        "hostnames": [
          "active-no-endpoint.example.test"
        ],
        "rules": [
          {
            "backendRefs": [
              {
                "name": "active-no-endpoint"
              }
            ]
          }
        ]
      },
      "status": {
        "parents": [
          {
            "parentRef": {
              "name": "internal"
            },
            "conditions": [
              {
                "type": "Accepted",
                "status": "True"
              },
              {
                "type": "ResolvedRefs",
                "status": "True"
              }
            ]
          }
        ]
      }
    },
    {
      "metadata": {
        "namespace": "smoke",
        "name": "suspended-by-spec",
        "ownerReferences": [
          {
            "apiVersion": "openclaw.rocks/v1alpha1",
            "kind": "OpenClawInstance",
            "uid": "suspended-by-spec"
          }
        ]
      },
      "spec": {
        "parentRefs": [
          {
            "name": "internal"
          }
        ],
        "hostnames": [
          "suspended-by-spec.example.test"
        ],
        "rules": [
          {
            "backendRefs": [
              {
                "name": "suspended-by-spec"
              }
            ]
          }
        ]
      },
      "status": {
        "parents": [
          {
            "parentRef": {
              "name": "internal"
            },
            "conditions": [
              {
                "type": "Accepted",
                "status": "True"
              },
              {
                "type": "ResolvedRefs",
                "status": "True"
              }
            ]
          }
        ]
      }
    },
    {
      "metadata": {
        "namespace": "smoke",
        "name": "suspended-by-phase",
        "ownerReferences": [
          {
            "apiVersion": "openclaw.rocks/v1alpha1",
            "kind": "OpenClawInstance",
            "uid": "suspended-by-phase"
          }
        ]
      },
      "spec": {
        "parentRefs": [
          {
            "name": "internal"
          }
        ],
        "hostnames": [
          "suspended-by-phase.example.test"
        ],
        "rules": [
          {
            "backendRefs": [
              {
                "name": "suspended-by-phase"
              }
            ]
          }
        ]
      },
      "status": {
        "parents": [
          {
            "parentRef": {
              "name": "internal"
            },
            "conditions": [
              {
                "type": "Accepted",
                "status": "True"
              },
              {
                "type": "ResolvedRefs",
                "status": "True"
              }
            ]
          }
        ]
      }
    },
    {
      "metadata": {
        "namespace": "smoke",
        "name": "absent-indeterminate",
        "ownerReferences": [
          {
            "apiVersion": "openclaw.rocks/v1alpha1",
            "kind": "OpenClawInstance",
            "uid": "missing"
          }
        ]
      },
      "spec": {
        "parentRefs": [
          {
            "name": "internal"
          }
        ],
        "hostnames": [
          "absent-indeterminate.example.test"
        ],
        "rules": [
          {
            "backendRefs": [
              {
                "name": "absent-indeterminate"
              }
            ]
          }
        ]
      },
      "status": {
        "parents": [
          {
            "parentRef": {
              "name": "internal"
            },
            "conditions": [
              {
                "type": "Accepted",
                "status": "True"
              },
              {
                "type": "ResolvedRefs",
                "status": "True"
              }
            ]
          }
        ]
      }
    },
    {
      "metadata": {
        "namespace": "smoke",
        "name": "resumed",
        "ownerReferences": [
          {
            "apiVersion": "openclaw.rocks/v1alpha1",
            "kind": "OpenClawInstance",
            "uid": "resumed"
          }
        ]
      },
      "spec": {
        "parentRefs": [
          {
            "name": "internal"
          }
        ],
        "hostnames": [
          "resumed.example.test"
        ],
        "rules": [
          {
            "backendRefs": [
              {
                "name": "resumed"
              }
            ]
          }
        ]
      },
      "status": {
        "parents": [
          {
            "parentRef": {
              "name": "internal"
            },
            "conditions": [
              {
                "type": "Accepted",
                "status": "True"
              },
              {
                "type": "ResolvedRefs",
                "status": "True"
              }
            ]
          }
        ]
      }
    },
    {
      "metadata": {
        "namespace": "smoke",
        "name": "executor-zero",
        "annotations": {
          "qa.smadja.dev/disabled-statefulset": "executor-zero"
        }
      },
      "spec": {
        "parentRefs": [
          {
            "name": "internal"
          }
        ],
        "hostnames": [
          "executor-zero.example.test"
        ],
        "rules": [
          {
            "backendRefs": [
              {
                "name": "executor-zero"
              }
            ]
          }
        ]
      },
      "status": {
        "parents": [
          {
            "parentRef": {
              "name": "internal"
            },
            "conditions": [
              {
                "type": "Accepted",
                "status": "True"
              },
              {
                "type": "ResolvedRefs",
                "status": "True"
              }
            ]
          }
        ]
      }
    },
    {
      "metadata": {
        "namespace": "smoke",
        "name": "executor-resumed",
        "annotations": {
          "qa.smadja.dev/disabled-statefulset": "executor-resumed"
        }
      },
      "spec": {
        "parentRefs": [
          {
            "name": "internal"
          }
        ],
        "hostnames": [
          "executor-resumed.example.test"
        ],
        "rules": [
          {
            "backendRefs": [
              {
                "name": "executor-resumed"
              }
            ]
          }
        ]
      },
      "status": {
        "parents": [
          {
            "parentRef": {
              "name": "internal"
            },
            "conditions": [
              {
                "type": "Accepted",
                "status": "True"
              },
              {
                "type": "ResolvedRefs",
                "status": "True"
              }
            ]
          }
        ]
      }
    }
  ]
}
JSON

jq '.items += [
  {
    "metadata": {
      "namespace": "smoke",
      "name": "public-annotation-only",
      "annotations": {
        "external-dns.kubernetes.io/gateway-hostname-source": "annotation-only",
        "qa.smadja.dev/expected-status": "200"
      }
    },
    "spec": {"parentRefs":[{"name":"internal"}],"hostnames":["public.example.test"]},
    "status": {"parents":[{"parentRef":{"name":"internal"},"conditions":[
      {"type":"Accepted","status":"True"},{"type":"ResolvedRefs","status":"True"}
    ]}]}
  },
  {
    "metadata": {
      "namespace": "smoke",
      "name": "public-annotation-only-stale-private-dns",
      "annotations": {
        "external-dns.kubernetes.io/gateway-hostname-source": "annotation-only",
        "qa.smadja.dev/expected-status": "200"
      }
    },
    "spec": {"parentRefs":[{"name":"internal"}],"hostnames":["stale-private.example.test"]},
    "status": {"parents":[{"parentRef":{"name":"internal"},"conditions":[
      {"type":"Accepted","status":"True"},{"type":"ResolvedRefs","status":"True"}
    ]}]}
  },
  {
    "metadata": {
      "namespace": "smoke",
      "name": "internal-annotation-only",
      "annotations": {
        "external-dns.kubernetes.io/gateway-hostname-source": "annotation-only",
        "qa.smadja.dev/expected-status": "200"
      }
    },
    "spec": {"parentRefs":[{"name":"internal"}],"hostnames":["internal.example.test"]},
    "status": {"parents":[{"parentRef":{"name":"internal"},"conditions":[
      {"type":"Accepted","status":"True"},{"type":"ResolvedRefs","status":"True"}
    ]}]}
  }
]' "$tmp/routes.json" >"$tmp/routes.updated.json"
mv "$tmp/routes.updated.json" "$tmp/routes.json"

cat >"$tmp/openclawinstances.json" <<'JSON'
{
  "items": [
    {"metadata": {"uid": "active-healthy"}, "spec": {"suspended": false}, "status": {"phase": "Running"}},
    {"metadata": {"uid": "active-no-endpoint"}, "spec": {"suspended": false}, "status": {"phase": "Running"}},
    {"metadata": {"uid": "suspended-by-spec"}, "spec": {"suspended": true}, "status": {"phase": "Running"}},
    {"metadata": {"uid": "suspended-by-phase"}, "spec": {"suspended": false}, "status": {"phase": "Suspended"}},
    {"metadata": {"uid": "resumed"}, "spec": {"suspended": false}, "status": {"phase": "Running"}}
  ]
}
JSON

cat >"$tmp/interceptorroutes.json" <<'JSON'
{
  "items": [
    {"spec": {"rules": [{"hosts": ["active-healthy.example.test"]}]}}
  ]
}
JSON

# Fake kubectl-ro.sh injected through KUBECTL_RO_SCRIPT (the script reads only via kro).
cat >"$tmp/kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

args="$*"
case "$args" in
  # PLT-693 : CRD lues namespace par namespace (kro-each-ns.sh) ; optio jamais lu.
  *'get namespaces -o json'*)
    printf '%s\n' '{"items":[{"metadata":{"name":"smoke"}},{"metadata":{"name":"optio"}}]}'
    ;;
  *' -n optio '*)
    echo "optio read: $args" >&2
    exit 97
    ;;
  *'get openclawinstances.openclaw.rocks -n smoke -o json'*)
    cat "$SMOKE_FIXTURE_DIR/openclawinstances.json"
    ;;
  *'get interceptorroutes -n smoke -o json'*)
    cat "$SMOKE_FIXTURE_DIR/interceptorroutes.json"
    ;;
  *'get httproutes.gateway.networking.k8s.io -A -o json'*)
    cat "$SMOKE_FIXTURE_DIR/routes.json"
    ;;
  *'get statefulset executor-zero -n smoke -o json'*)
    printf '%s\n' '{"metadata":{"generation":3},"spec":{"replicas":0},"status":{"observedGeneration":3,"replicas":0,"readyReplicas":0}}'
    ;;
  *'get statefulset executor-resumed -n smoke -o json'*)
    printf '%s\n' '{"metadata":{"generation":4},"spec":{"replicas":1},"status":{"observedGeneration":4,"replicas":1,"readyReplicas":0}}'
    ;;
  *'get endpointslices.discovery.k8s.io'*)
    service="${args##*kubernetes.io/service-name=}"
    service="${service%% *}"
    case "$service" in
      active-healthy|resumed)
        printf '%s\n' '{"items":[{"endpoints":[{"conditions":{"ready":true}}]}]}'
        ;;
      *)
        printf '%s\n' '{"items":[]}'
        ;;
    esac
    ;;
  *)
    printf 'unexpected kubectl-ro call: %s\n' "$args" >&2
    exit 1
    ;;
esac
SH

cat >"$tmp/bin/dig" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *public.example.test*) printf '%s\n' '1.1.1.1' ;;
  *stale-private.example.test*) printf '%s\n' '10.0.20.53' ;;
  *) printf '%s\n' '10.0.20.192' ;;
esac
SH

cat >"$tmp/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$SMOKE_CURL_LOG"
case "$*" in
  *public.example.test*) printf '200\n' ;;
  *stale-private.example.test*) printf '200\n' ;;
  *internal.example.test*) printf '200\n' ;;
  *active-healthy.example.test*)
    if ! grep -q 'KEDA_WARMUP_MARKER' "$SMOKE_CURL_LOG"; then
      printf '%s\n' 'KEDA_WARMUP_MARKER' >>"$SMOKE_CURL_LOG"
      printf '000\n'
    else
      printf '200\n'
    fi
    ;;
  *resumed.example.test*) printf '200\n' ;;
  *) printf '503\n' ;;
esac
SH

# a direct kubectl call is a failure: the script must go through kubectl-ro.sh
cat >"$tmp/bin/kubectl" <<'SH'
#!/usr/bin/env bash
echo "DIRECT_KUBECTL $*" >&2
exit 99
SH
chmod +x "$tmp/bin/kubectl" "$tmp/kubectl-ro.sh" "$tmp/bin/dig" "$tmp/bin/curl"
: >"$tmp/curl.log"
output=""
status=0
if output="$(
  PATH="$tmp/bin:$PATH" \
    SMOKE_FIXTURE_DIR="$tmp" \
    SMOKE_CURL_LOG="$tmp/curl.log" \
    KUBECTL_RO_SCRIPT="$tmp/kubectl-ro.sh" \
    KEDA_WAKE_RETRY_DELAY_SECONDS=0 \
    ARTIFACT_DIR="$tmp/artifacts" \
    bash "$repo_root/scripts/runtime-smoke.sh"
)"; then
  status=0
else
  status=$?
fi

[[ "$status" -ne 0 ]] || { printf 'expected active failures in fixture\n%s\n' "$output" >&2; exit 1; }
[[ "$output" == *'RUNTIME_SMOKE_TESTED=8'* ]] || { printf '%s\n' "$output" >&2; exit 1; }
[[ "$output" == *'RUNTIME_SMOKE_FAILURES=4'* ]] || { printf '%s\n' "$output" >&2; exit 1; }
[[ "$output" == *'RUNTIME_SMOKE_SKIPPED_DISABLED_BY_DESIGN=3'* ]] || { printf '%s\n' "$output" >&2; exit 1; }

report="$tmp/artifacts/results.jsonl"
[[ "$(jq -s 'length' "$report")" == 11 ]] || exit 1
[[ "$(jq -s '[.[] | select(.result == "PASS")] | length' "$report")" == 4 ]] || exit 1
[[ "$(jq -s '[.[] | select(.result == "FAIL")] | length' "$report")" == 4 ]] || exit 1
[[ "$(jq -s '[.[] | select(.result == "SKIPPED_DISABLED_BY_DESIGN")] | length' "$report")" == 3 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "active-no-endpoint" and .result == "FAIL" and (.reasons | contains("no-ready-endpoint")))] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "absent-indeterminate" and .result == "FAIL")] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "resumed" and .result == "PASS")] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "active-healthy" and .result == "PASS" and .kedaManaged == true and .httpAttempts == 2)] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "executor-zero" and .result == "SKIPPED_DISABLED_BY_DESIGN" and .reasons == "statefulset-zero-replicas")] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "executor-resumed" and .result == "FAIL")] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "public-annotation-only" and .result == "PASS" and .dnsSource == "annotation-only")] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "public-annotation-only-stale-private-dns" and .result == "FAIL" and (.reasons | contains("private-dns")))] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "internal-annotation-only" and .result == "PASS" and .dns == "10.0.20.192")] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "active-healthy" and .routePass == true and .workloadPass == "NOT_MEASURED" and .functionalPass == "NOT_EXECUTED")] | length' "$report")" == 1 ]] || exit 1
[[ "$(jq -s '[.[] | select(.route == "executor-zero" and .routePass == "NOT_EXECUTED" and .functionalPass == "NOT_EXECUTED")] | length' "$report")" == 1 ]] || exit 1
if grep -q 'executor-zero' "$tmp/curl.log"; then
  printf 'zero-scaled executor route must not be probed\n' >&2
  exit 1
fi
if grep -q 'suspended-by-' "$tmp/curl.log"; then
  printf 'suspended routes must not be probed\n' >&2
  exit 1
fi
if grep -q -- '--resolve public.example.test:443:10.0.20.192' "$tmp/curl.log"; then
  printf 'annotation-only hosts must use their public DNS path\n' >&2
  exit 1
fi
if ! grep -q -- '--resolve internal.example.test:443:10.0.20.192' "$tmp/curl.log"; then
  printf 'annotation-only hosts with private DNS must use the internal gateway path\n' >&2
  exit 1
fi

# Mode résumé (celui des agents) : le verdict doit refléter les échecs du rapport.
summary_status=0
summary="$(
  PATH="$tmp/bin:$PATH" SMOKE_FIXTURE_DIR="$tmp" SMOKE_CURL_LOG="$tmp/curl.log" \
    KUBECTL_RO_SCRIPT="$tmp/kubectl-ro.sh" KEDA_WAKE_RETRY_DELAY_SECONDS=0 \
    ARTIFACT_DIR="$tmp/artifacts-summary" OUTPUT=summary bash "$repo_root/scripts/runtime-smoke.sh"
)" || summary_status=$?
[[ "$summary_status" -ne 0 ]] || { printf 'summary mode must exit non-zero on failures\n%s\n' "$summary" >&2; exit 1; }
grep -qx 'VERIFY=FAIL' <<<"$summary" || { printf 'summary mode must print VERIFY=FAIL\n%s\n' "$summary" >&2; exit 1; }
grep -qx 'FAILURES=4' <<<"$summary" || { printf 'summary mode must count 4 failures\n%s\n' "$summary" >&2; exit 1; }
rm -f "$(sed -n 's/^EVIDENCE=//p' <<<"$summary")"

printf '%s\n' 'RUNTIME_SMOKE_SUSPENSION_TEST=PASS'
