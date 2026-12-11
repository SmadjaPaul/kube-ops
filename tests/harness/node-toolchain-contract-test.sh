#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
node "$repo_root/scripts/check-node-toolchain.mjs"
node --test "$repo_root/tests/harness/node-toolchain-contract-test.mjs"
