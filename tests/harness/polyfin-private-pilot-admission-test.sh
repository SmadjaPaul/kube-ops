#!/usr/bin/env bash
set -euo pipefail

policy=.github/polyfin/private-pilot-admission.json
checker=scripts/polyfin-admission-check.sh
image="$(jq -er '.image.repository + ":" + .image.tag + "@" + .image.digest' "$policy")"
tmpdir="$(mktemp -d /tmp/polyfin-admission-test.XXXXXX)"
trap 'rm -rf "$tmpdir"' EXIT

jq -r '.acceptedFindings[] | "target\t" + .id + "\tpkg\t1\t" + (if .disposition == "fixed-required" then "1.0" else "UNFIXED" end) + "\tHIGH\t" + (if .disposition == "fixed-required" then "fixed" else "affected" end)' "$policy" > "$tmpdir/findings.tsv"

POLYFIN_ADMISSION_NOW=2026-12-07T12:00:00Z "$checker" \
  --image "$image" --findings "$tmpdir/findings.tsv" --policy "$policy"

if POLYFIN_ADMISSION_NOW=2026-12-07T12:00:00Z "$checker" \
  --image "${image%@*}@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" \
  --findings "$tmpdir/findings.tsv" --policy "$policy"; then
  echo 'expected digest mismatch to fail' >&2
  exit 1
fi

printf 'target\tCVE-2099-0001\tpkg\t1\tUNFIXED\tHIGH\taffected\n' >> "$tmpdir/findings.tsv"
if POLYFIN_ADMISSION_NOW=2026-12-07T12:00:00Z "$checker" \
  --image "$image" --findings "$tmpdir/findings.tsv" --policy "$policy"; then
  echo 'expected unaccepted CVE to fail' >&2
  exit 1
fi

# Expiry negative on the clean findings (without the synthetic CVE), so it
# fails for the expiry itself.
sed -i.bak '/CVE-2099-0001/d' "$tmpdir/findings.tsv"
if output="$(POLYFIN_ADMISSION_NOW=2026-12-21T00:00:00Z "$checker" \
  --image "$image" --findings "${tmpdir}/findings.tsv" --policy "$policy" 2>&1)"; then
  echo 'expected expired admission to fail' >&2
  exit 1
fi
grep -Fq 'expiredAt=' <<< "$output" || { echo "expiry negative failed for another reason: $output" >&2; exit 1; }

echo 'POLYFIN_ADMISSION_TEST=PASS positive; digest/new-CVE/expiry negatives rejected'
