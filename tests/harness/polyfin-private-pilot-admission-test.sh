#!/usr/bin/env bash
set -euo pipefail

policy=.github/polyfin/private-pilot-admission.json
checker=scripts/polyfin-admission-check.sh
image="$(jq -er '.image.repository + ":" + .image.tag + "@" + .image.digest' "$policy")"
tmpdir="$(mktemp -d /tmp/polyfin-admission-test.XXXXXX)"
trap 'rm -rf "$tmpdir"' EXIT

jq -r '.acceptedFindings[] | "target\t" + .id + "\tpkg\t1\t" + (if .disposition == "fixed-required" then "1.0" else "UNFIXED" end) + "\tHIGH\t" + (if .disposition == "fixed-required" then "fixed" else "affected" end)' "$policy" > "$tmpdir/findings.tsv"

POLYFIN_ADMISSION_NOW=2026-12-15T12:00:00Z "$checker" \
  --image "$image" --findings "$tmpdir/findings.tsv" --policy "$policy"

if POLYFIN_ADMISSION_NOW=2026-12-15T12:00:00Z "$checker" \
  --image "${image%@*}@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" \
  --findings "$tmpdir/findings.tsv" --policy "$policy"; then
  echo 'expected digest mismatch to fail' >&2
  exit 1
fi

printf 'target\tCVE-2099-0001\tpkg\t1\tUNFIXED\tHIGH\taffected\n' >> "$tmpdir/findings.tsv"
if POLYFIN_ADMISSION_NOW=2026-12-15T12:00:00Z "$checker" \
  --image "$image" --findings "$tmpdir/findings.tsv" --policy "$policy"; then
  echo 'expected unaccepted CVE to fail' >&2
  exit 1
fi

# Expiry negatives on the clean findings (without the synthetic CVE): a date
# added to the undated public policy, and the "none" marker removed. The clock
# is fixed: with the real one, the added date expired on 2027-01-01.
sed -i.bak '/CVE-2099-0001/d' "$tmpdir/findings.tsv"
for expr in '.approval.expiresAt = "2027-01-01T00:00:00Z"' 'del(.perimeter.publicDecision.expiry)'; do
  jq "$expr" "$policy" >"$tmpdir/expiry.json"
  if output="$(POLYFIN_ADMISSION_NOW=2026-12-15T12:00:00Z "$checker" --image "$image" --findings "$tmpdir/findings.tsv" --policy "$tmpdir/expiry.json" 2>&1)"; then
    echo "expected expiry negative to fail: $expr" >&2
    exit 1
  fi
  grep -Eq 'perimeter is not bounded|missing expiry' <<< "$output" || { echo "expiry negative failed for another reason: $output" >&2; exit 1; }
done

echo 'POLYFIN_ADMISSION_TEST=PASS positive; digest/new-CVE/expiry-marker negatives rejected'
