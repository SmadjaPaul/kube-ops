#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "--self-test" ]]; then
  root="$(cd "$(dirname "$0")/.." && pwd)"
  checker="$root/scripts/polyfin-admission-check.sh"
  policy="$root/.github/polyfin/private-pilot-admission-v060.json"
  image="$(jq -er '.image.repository + ":" + .image.tag + "@" + .image.digest' "$policy")"
  tmpdir="$(mktemp -d /tmp/polyfin-tier-test.XXXXXX)"
  trap 'rm -rf "$tmpdir"' EXIT
  printf '%s\n' \
    $'target\tCVE-2026-6653\tlibxml2\t1\tUNFIXED\tCRITICAL\taffected' \
    $'target\tCVE-2025-69720\tlibtinfo6\t1\tUNFIXED\tHIGH\taffected' \
    $'target\tCVE-2026-103111\tlibpcre2-8-0\t1\t10.46-1~deb13u3\tHIGH\tfixed' \
    >"$tmpdir/findings.tsv"

  POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$policy" >/dev/null

  jq '.blockedFindings = ["CVE-2026-6653"]' "$policy" >"$tmpdir/blocked.json"
  if POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/blocked.json" >/dev/null 2>&1; then exit 1; fi
  jq '.admission.expiresAt = "2026-11-04T23:59:59Z"' "$policy" >"$tmpdir/expired.json"
  if POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/expired.json" >/dev/null 2>&1; then exit 1; fi
  jq '.perimeter.externalRoute = true' "$policy" >"$tmpdir/external.json"
  if POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/external.json" >/dev/null 2>&1; then exit 1; fi
  jq '.workload.nonRoot = false' "$policy" >"$tmpdir/privileged.json"
  if POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/privileged.json" >/dev/null 2>&1; then exit 1; fi
  jq '.securityTier = "T1" | .admission.mode = "strict" | del(.riskRegister,.blockedFindings)' "$policy" >"$tmpdir/strict.json"
  if POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/strict.json" >/dev/null 2>&1; then exit 1; fi
  [[ "$(wc -l <"$tmpdir/findings.tsv" | tr -d ' ')" == 3 ]]

  # public-tunnel-app-auth: one positive, then each bound removed in turn.
  jq '.perimeter += {mode: "public-tunnel-app-auth", publicExposure: true, externalRoute: true, hostname: "tv.smadja.dev", cloudflareAccess: false,
        publicDecision: {decidedBy: "owner", decidedAt: "2026-11-04", quote: "public via tunnel", maxDays: 7},
        allowedRoutes: ["aiostreams-family|tv.smadja.dev|gateway/external,gateway/internal|polyfin:80", "polyfin-media|media.smadja.dev|gateway/internal|polyfin:80"]}
      | .approval.expiresAt = "2026-11-11T23:59:59Z" | del(.admission.expiresAt)
      | (.riskRegister[]?, .acceptedFindings[]?, .t2ResidualFindings[]?) |= (if .controls then .controls |= map(select(test("Private LAN/VPN|No public route|No world:443|Cilium egress allowlist|Internal Gateway only") | not)) else . end)
      | (.riskRegister[]?, .acceptedFindings[]?, .t2ResidualFindings[]?) |= (if .rationale then .rationale |= gsub("(?i)(for|only for) the private (non-root )?pilot"; "for a private perimeter, not re-triaged for public exposure") else . end)' \
    "$policy" >"$tmpdir/public.json"
  POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/public.json" >/dev/null
  public_negatives=(
    '.perimeter.hostname = "media.smadja.dev"'
    '.perimeter.publicExposure = false'
    '.perimeter.cloudflareAccess = null'
    'del(.perimeter.publicDecision)'
    '.perimeter.publicDecision.decidedBy = "agent"'
    '.perimeter.publicDecision.maxDays = 30'
    '.approval.expiresAt = "2026-11-20T23:59:59Z"'
    '.securityTier = "T3"'
    '.perimeter.allowedRoutes += ["polyfin-media|media.smadja.dev|gateway/external,gateway/internal|polyfin:80"]'
    '.perimeter.allowedRoutes += ["x|x.smadja.dev|gateway/external#https|polyfin:80"]'
    '.perimeter.publicDecision.decidedAt = "2027-06-01" | .approval.expiresAt = "2027-06-08T23:59:59Z"'
    '.perimeter.publicDecision.decidedAt = "2026-11-06"'
    '.perimeter.publicDecision.decidedAt = "2026-11-04T00:00:00Z"'
    '.admission.expiresAt = "2026-11-11T23:59:59Z"'
    '.riskRegister[0].rationale = "Accepted only for the private pilot while no public route is admitted."'
    '.riskRegister[0].controls = ["Private LAN/VPN perimeter"]'
    '.perimeter.mode = "public-anything"'
  )
  for expr in "${public_negatives[@]}"; do
    jq "$expr" "$tmpdir/public.json" >"$tmpdir/public-negative.json"
    if POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/public-negative.json" >/dev/null 2>&1; then
      echo "POLYFIN_SECURITY_TIER_TEST=FAIL public-tunnel negative accepted: $expr" >&2
      exit 1
    fi
  done
  # Single owner renewal (PLT-742c): one positive, then each bound removed.
  jq '.perimeter.publicDecision += {renewals: 1, renewal: {decidedBy: "owner", decidedAt: "2026-11-05", quote: "renew once", days: 7, renewable: false}}
      | .approval.expiresAt = "2026-11-18T23:59:59Z"' "$tmpdir/public.json" >"$tmpdir/renewed.json"
  POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/renewed.json" >/dev/null
  renewal_negatives=(
    '.perimeter.publicDecision.renewals = 2'
    '.perimeter.publicDecision.renewals = "1"'
    'del(.perimeter.publicDecision.renewal)'
    '.perimeter.publicDecision.renewal.renewable = true'
    'del(.perimeter.publicDecision.renewal.renewable)'
    '.perimeter.publicDecision.renewal.decidedBy = "agent"'
    '.perimeter.publicDecision.renewal.days = 14 | .approval.expiresAt = "2026-11-25T23:59:59Z"'
    '.perimeter.publicDecision.renewal.decidedAt = "2026-11-06"'
    '.perimeter.publicDecision.renewal.decidedAt = "2026-11-03"'
    '.approval.expiresAt = "2026-11-19T23:59:59Z"'
    '.perimeter.publicDecision.renewals = 0'
    'del(.perimeter.publicDecision.renewals)'
    '.perimeter.publicDecision.renewals = 1.5'
  )
  for expr in "${renewal_negatives[@]}"; do
    jq "$expr" "$tmpdir/renewed.json" >"$tmpdir/renewal-negative.json"
    if POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/renewal-negative.json" >/dev/null 2>&1; then
      echo "POLYFIN_SECURITY_TIER_TEST=FAIL renewal negative accepted: $expr" >&2
      exit 1
    fi
  done
  # Two expiry fields that disagree are refused in every mode.
  jq '.approval.expiresAt = "2026-12-31T23:59:59Z"' "$policy" >"$tmpdir/two-expiries.json"
  if POLYFIN_ADMISSION_NOW=2026-11-05T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/two-expiries.json" >/dev/null 2>&1; then
    echo 'POLYFIN_SECURITY_TIER_TEST=FAIL disagreeing expiry fields accepted' >&2
    exit 1
  fi
  echo "POLYFIN_SECURITY_TIER_TEST=PASS T2 residual/critical bounded; active/expired/external/privilege/strict negatives rejected; public-tunnel positive and ${#public_negatives[@]} negatives; single renewal positive and ${#renewal_negatives[@]} negatives"
  exit 0
fi

usage() {
  echo "usage: $0 --image IMAGE@DIGEST --findings TSV --policy JSON" >&2
  exit 2
}

image=""
findings=""
policy=""
while (($#)); do
  case "$1" in
    --image) image="${2:-}"; shift 2 ;;
    --findings) findings="${2:-}"; shift 2 ;;
    --policy) policy="${2:-}"; shift 2 ;;
    *) usage ;;
  esac
done

[[ -n "$image" && -f "$findings" && -f "$policy" ]] || usage
command -v jq >/dev/null || { echo 'jq is required' >&2; exit 2; }
command -v date >/dev/null || { echo 'date is required' >&2; exit 2; }

to_epoch() {
  if date -u -d "$1" +%s 2>/dev/null; then
    return 0
  fi
  date -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null
}

repository="$(jq -er '.image.repository' "$policy")"
tag="$(jq -er '.image.tag' "$policy")"
digest="$(jq -er '.image.digest' "$policy")"
platform="$(jq -er '.image.platform' "$policy")"
expires="$(jq -er '.admission.expiresAt // .approval.expiresAt' "$policy")"
# Single expiry source: when both fields exist they must be equal, so a reader
# of approval.expiresAt (expiry workflow, contract test) sees the real date.
jq -e '(.admission.expiresAt == null) or (.approval.expiresAt == null) or (.admission.expiresAt == .approval.expiresAt)' "$policy" >/dev/null || {
  echo 'POLYFIN_ADMISSION=FAIL admission.expiresAt and approval.expiresAt disagree' >&2
  exit 1
}

[[ "$platform" == "linux/amd64" ]] || { echo "POLYFIN_ADMISSION=FAIL platform=$platform" >&2; exit 1; }
expected_image="$repository:$tag@$digest"
[[ "$image" == "$expected_image" ]] || {
  echo "POLYFIN_ADMISSION=FAIL image=$image expected=$expected_image" >&2
  exit 1
}

now_input="${POLYFIN_ADMISSION_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
now_epoch="$(to_epoch "$now_input")" || {
  echo "POLYFIN_ADMISSION=FAIL invalid current time: $now_input" >&2
  exit 1
}
expiry_epoch="$(to_epoch "$expires")" || {
  echo "POLYFIN_ADMISSION=FAIL invalid expiry: $expires" >&2
  exit 1
}
(( now_epoch < expiry_epoch )) || {
  echo "POLYFIN_ADMISSION=FAIL expiredAt=$expires now=$now_input" >&2
  exit 1
}

# T2/T3 pilot policies deliberately separate complete scan evidence from the
# admission verdict.  The legacy policy shape remains strict by default so
# existing T0/T1-like callers cannot silently become risk-accepted.
admission_mode="$(jq -r '.admission.mode // "strict"' "$policy")"
if [[ "$admission_mode" == "risk-accepted" ]]; then
  tier="$(jq -er '.securityTier' "$policy")"
  [[ "$tier" == "T2" || "$tier" == "T3" ]] || {
    echo "POLYFIN_ADMISSION=FAIL risk-accepted policy requires T2 or T3, got $tier" >&2
    exit 1
  }

  # Two perimeters only. Private (default): no public exposure, no external
  # route. public-tunnel-app-auth: an explicit owner decision to serve exactly
  # tv.smadja.dev through the Cloudflare Tunnel with application auth; T2 only,
  # bounded to publicDecision.maxDays (<= 7), and no finding may still claim a
  # private-perimeter control or rationale. decidedAt is a calendar date
  # (YYYY-MM-DD, no time recorded); the window ends at most on decision day +
  # maxDays, 23:59:59Z. decidedBy "owner" is only a string written in the JSON:
  # the real guard is the owner's merge of the change, the date checks below
  # only stop a forward-dated decision from stretching the window.
  perimeter_mode="$(jq -r '.perimeter.mode // "private"' "$policy")"
  case "$perimeter_mode" in
    private)
      jq -e '.perimeter.publicExposure == false and .perimeter.externalRoute == false' "$policy" >/dev/null || {
        echo 'POLYFIN_ADMISSION=FAIL private perimeter declares public exposure or an external route' >&2
        exit 1
      }
      ;;
    public-tunnel-app-auth)
      [[ "$tier" == "T2" ]] || {
        echo "POLYFIN_ADMISSION=FAIL public-tunnel-app-auth requires T2, got $tier" >&2
        exit 1
      }
      jq -e '
        .perimeter.publicExposure == true and
        .perimeter.externalRoute == true and
        .perimeter.hostname == "tv.smadja.dev" and
        .perimeter.cloudflareAccess == false and
        .perimeter.publicDecision.decidedBy == "owner" and
        (.perimeter.publicDecision.decidedAt | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and
        (.approval.expiresAt | type == "string") and (.admission.expiresAt == null) and
        (.perimeter.publicDecision.quote | type == "string" and length > 0) and
        (.perimeter.publicDecision.maxDays | type == "number" and . >= 1 and . <= 7) and
        (.perimeter.allowedRoutes | type == "array" and length >= 1) and
        ([.perimeter.allowedRoutes[] | select(split("|")[1] != "tv.smadja.dev" and (split("|")[2] | split(",") | map(split("/")[-1] | split("#")[0]) | index("external")))] | length == 0)
      ' "$policy" >/dev/null || {
        echo 'POLYFIN_ADMISSION=FAIL public-tunnel-app-auth perimeter is not bounded (hostname, owner decision date, maxDays <= 7, approval.expiresAt only, allowedRoutes)' >&2
        exit 1
      }
      decided="$(jq -er '.perimeter.publicDecision.decidedAt' "$policy")"
      max_days="$(jq -er '.perimeter.publicDecision.maxDays' "$policy")"
      decided_epoch="$(to_epoch "${decided}T00:00:00Z")" || {
        echo "POLYFIN_ADMISSION=FAIL invalid publicDecision.decidedAt: $decided" >&2
        exit 1
      }
      (( decided_epoch <= now_epoch )) || {
        echo "POLYFIN_ADMISSION=FAIL public decision $decided is in the future (now=$now_input)" >&2
        exit 1
      }
      # One owner renewal at most (PLT-742c): renewals is 0 or 1, never more.
      # A renewal needs its own owner decision (calendar date not after now,
      # not before the original decision) and adds at most 7 days to both
      # bounds below; the policy must say it is not renewable again.
      jq -e '(.perimeter.publicDecision.renewals // 0) | type == "number"' "$policy" >/dev/null || {
        echo 'POLYFIN_ADMISSION=FAIL publicDecision.renewals must be a number' >&2
        exit 1
      }
      renewals="$(jq -r '.perimeter.publicDecision.renewals // 0' "$policy")"
      renew_days=0
      case "$renewals" in
        0) jq -e '.perimeter.publicDecision.renewal == null' "$policy" >/dev/null || {
             echo 'POLYFIN_ADMISSION=FAIL renewal block present but renewals is 0' >&2
             exit 1
           } ;;
        1)
          jq -e '
            (.perimeter.publicDecision.renewal | type == "object") and
            .perimeter.publicDecision.renewal.decidedBy == "owner" and
            (.perimeter.publicDecision.renewal.decidedAt | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and
            (.perimeter.publicDecision.renewal.quote | type == "string" and length > 0) and
            (.perimeter.publicDecision.renewal.days | type == "number" and . >= 1 and . <= 7 and . == floor) and
            .perimeter.publicDecision.renewal.renewable == false' "$policy" >/dev/null || {
            echo 'POLYFIN_ADMISSION=FAIL renewal must be owner-decided, dated, quoted, days 1..7 and renewable=false' >&2
            exit 1
          }
          renew_decided="$(jq -er '.perimeter.publicDecision.renewal.decidedAt' "$policy")"
          renew_epoch="$(to_epoch "${renew_decided}T00:00:00Z")" || {
            echo "POLYFIN_ADMISSION=FAIL invalid renewal.decidedAt: $renew_decided" >&2
            exit 1
          }
          (( renew_epoch >= decided_epoch && renew_epoch <= now_epoch )) || {
            echo "POLYFIN_ADMISSION=FAIL renewal decision $renew_decided is before the decision or in the future (now=$now_input)" >&2
            exit 1
          }
          renew_days="$(jq -er '.perimeter.publicDecision.renewal.days' "$policy")"
          ;;
        *)
          echo "POLYFIN_ADMISSION=FAIL renewals=$renewals: a single renewal is the maximum" >&2
          exit 1 ;;
      esac
      (( expiry_epoch <= decided_epoch + (max_days + renew_days + 1) * 86400 )) || {
        echo "POLYFIN_ADMISSION=FAIL public exposure expiry $expires exceeds decision day $decided + ${max_days}d + ${renew_days}d renewal" >&2
        exit 1
      }
      (( expiry_epoch <= now_epoch + (max_days + renew_days + 1) * 86400 )) || {
        echo "POLYFIN_ADMISSION=FAIL public exposure expiry $expires exceeds now + ${max_days}d + ${renew_days}d renewal (now=$now_input)" >&2
        exit 1
      }
      stale="$(jq -r '[(.riskRegister[]?, .acceptedFindings[]?, .t2ResidualFindings[]?) | select(any(.controls[]?; test("Private LAN/VPN|No public route|No world:443|Cilium egress allowlist|Internal Gateway only")) or ((.rationale // "") | test("(?i)(for|only for) the private (non-root )?pilot|while no public route|private LAN/VPN only"))) | (.id // "unidentified")] | join(",")' "$policy")"
      [[ -z "$stale" ]] || {
        echo "POLYFIN_ADMISSION=FAIL findings still claim private-perimeter controls or rationales under public exposure: $stale" >&2
        exit 1
      }
      ;;
    *)
      echo "POLYFIN_ADMISSION=FAIL unknown perimeter.mode $perimeter_mode" >&2
      exit 1
      ;;
  esac

  jq -e '
    .perimeter.networkPolicyMaintained == true and
    .perimeter.credentialsIsolated == true and
    .workload.nonRoot == true and
    .workload.readOnlyRootFilesystem == true and
    .workload.serviceAccountToken == false and
    .workload.allCapabilitiesDropped == true and
    (.perimeter.unauthorizedPrivileges | not)
  ' "$policy" >/dev/null || {
    echo 'POLYFIN_ADMISSION=FAIL T2/T3 perimeter or privilege controls are not bounded' >&2
    exit 1
  }
fi

accepted="$(mktemp)"
observed="$(mktemp)"
unexpected="$(mktemp)"
unused="$(mktemp)"
trap 'rm -f "$accepted" "$observed" "$unexpected" "$unused"' EXIT

jq -r '.acceptedFindings[]?.id // empty' "$policy" | sort -u > "$accepted"
awk -F '\t' 'NF >= 2 && $2 != "" { print $2 }' "$findings" | sort -u > "$observed"

[[ -s "$observed" ]] || { echo 'POLYFIN_ADMISSION=FAIL no Trivy findings supplied' >&2; exit 1; }

if [[ "$admission_mode" == "risk-accepted" ]]; then
  tracked="$(mktemp)"
  blocked="$(mktemp)"
  affected="$(mktemp)"
  trap 'rm -f "$accepted" "$observed" "$unexpected" "$unused" "$tracked" "$blocked" "$affected"' EXIT
  jq -r '(.riskRegister[]?, .acceptedFindings[]?, .t2ResidualFindings[]?) | .id' "$policy" | sort -u > "$tracked"
  jq -r '.blockedFindings[]? // empty' "$policy" | sort -u > "$blocked"
  awk -F '\t' 'NF >= 2 && $2 != "" && ($7 == "" || $7 != "fixed") { print $2 }' "$findings" | sort -u > "$affected"

  comm -13 "$tracked" "$observed" > "$unexpected"
  if [[ -s "$unexpected" ]]; then
    echo 'POLYFIN_ADMISSION=FAIL unreviewed CVEs in complete scan:' >&2
    cat "$unexpected" >&2
    exit 1
  fi

  if comm -12 "$blocked" "$affected" | grep -q .; then
    echo 'POLYFIN_ADMISSION=FAIL actively exploited/reachable grave CVE is present' >&2
    comm -12 "$blocked" "$affected" >&2
    exit 1
  fi

  for cve in $(jq -r '.mustBeAbsent[]? // empty' "$policy"); do
    if grep -Fxq "$cve" "$affected"; then
      echo "POLYFIN_ADMISSION=FAIL corrected CVE returned: $cve" >&2
      exit 1
    fi
  done

  jq -e '[((.riskRegister[]?, .acceptedFindings[]?, .t2ResidualFindings[]?)) | select(.id == "CVE-2026-6653" and .severity == "CRITICAL" and (.disposition == "temporary-risk-acceptance" or .disposition == null))] | length == 1' "$policy" >/dev/null || {
    echo 'POLYFIN_ADMISSION=FAIL CVE-2026-6653 requires an explicit temporary acceptance' >&2
    exit 1
  }

  echo "POLYFIN_ADMISSION=PASS tier=$tier image=$image platform=$platform scanned=$(wc -l < "$observed" | tr -d ' ') affected=$(wc -l < "$affected" | tr -d ' ') expires=$expires"
  exit 0
fi

comm -23 "$observed" "$accepted" > "$unexpected"
if [[ -s "$unexpected" ]]; then
  echo 'POLYFIN_ADMISSION=FAIL unaccepted CVEs:' >&2
  cat "$unexpected" >&2
  exit 1
fi

comm -13 "$observed" "$accepted" > "$unused"
if [[ -s "$unused" ]]; then
  echo 'POLYFIN_ADMISSION=FAIL accepted CVEs absent from the bound scan:' >&2
  cat "$unused" >&2
  exit 1
fi

for cve in $(jq -r '.mustBeAbsent[]' "$policy"); do
  if grep -Fxq "$cve" "$observed"; then
    echo "POLYFIN_ADMISSION=FAIL corrected CVE returned: $cve" >&2
    exit 1
  fi
done

[[ "$(jq '[.acceptedFindings[] | select(.id == "CVE-2026-6653")] | length' "$policy")" == "1" ]] || {
  echo 'POLYFIN_ADMISSION=FAIL CVE-2026-6653 must have its own acceptance entry' >&2
  exit 1
}

echo "POLYFIN_ADMISSION=PASS image=$image platform=$platform accepted=$(wc -l < "$accepted" | tr -d ' ') expires=$expires"
