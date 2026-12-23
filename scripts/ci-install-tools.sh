#!/usr/bin/env bash
# Installs the pinned tools the post-merge job needs on the stock ARC runner image (PLT-390 lot 3):
# kubectl, jq, yq, just, kustomize, helm, gh, into ~/.local/bin. Each download is checked against a pinned sha256
# (linux/amd64 on the homelab runner, linux/arm64 on the OKE runner, PLT-407; arm64 sums match the official checksum files).
# Hosts: dl.k8s.io, get.helm.sh, github.com release assets (allowed by the egress policy of the kube-ops scale set).
# Usage: bash scripts/ci-install-tools.sh   (then PATH="$HOME/.local/bin:$PATH")
set -euo pipefail
case "$(uname -m)" in
  x86_64) arch=amd64; just_arch=x86_64
    sha_kubectl=ebbd080e7c2e275093b55915722043257eb24004363e20acb3c4d71919f88336
    sha_jq=b1c22172dd303f3be49e935aa56aa48a8b7a46e0bc838b4997d3bb451495870f
    sha_yq=6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9
    sha_just=c8f0c3c43a4ad4061857a491dce23427f2828f24cff2ebb6dd8d8024ba79a131
    sha_kustomize=029a7f0f4e1932c52a0476cf02a0fd855c0bb85694b82c338fc648dcb53a819d
    sha_helm=86584a54def73570558f66f5111cc53dfed56689637ae32c1201205d494f54fb
    sha_gh=4c806978ffce1cec70853302a56d70ac6da4f19bae7adca4e1a8ab00633dd91d ;;
  aarch64|arm64) arch=arm64; just_arch=aarch64
    sha_kubectl=3d86f24401c41ae5a46ac50eef8865fe891d3647d324a0836f6c63757a126e62
    sha_jq=8b85c817833814ddca00a144c33705546355afccf0cf39b188f3cdb48b852309
    sha_yq=69d0349df0e6b6bcedc7261d4672c09169505fbbbce277e4a20dcec8ee7580e9
    sha_just=0f87f3faa0b6de4316e75e599543d9011476299702015191ad085870466125ca
    sha_kustomize=0953ea3e476f66d6ddfcd911d750f5167b9365aa9491b2326398e289fef2c142
    sha_helm=31c5794dd55c66a51e6b7d2e2ac7a114ae8b1de41ff1d9ba51748ac973b06a08
    sha_gh=ee32df2323c8847f5fac6cb6b4b69ca75828e9329a8f22f677021f7b3306ce63 ;;
  *) echo "ci-install-tools: linux/amd64 or linux/arm64 only (got $(uname -m))" >&2; exit 2 ;;
esac
bin=${CI_TOOLS_BIN:-$HOME/.local/bin}; mkdir -p "$bin"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ci-tools.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
sha_of() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
fetch() { # URL SHA256 DEST
  curl -fsSL --max-time 120 -o "$3" "$1"
  [[ $(sha_of "$3") == "$2" ]] || { echo "ci-install-tools: sha256 mismatch for $1" >&2; exit 2; }
}
need() { command -v "$1" >/dev/null 2>&1 && [[ ${CI_TOOLS_FORCE:-} != 1 ]]; }
need kubectl || { fetch https://dl.k8s.io/release/v1.36.3/bin/linux/$arch/kubectl $sha_kubectl "$bin/kubectl"; chmod +x "$bin/kubectl"; }
need jq || { fetch https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-linux-$arch $sha_jq "$bin/jq"; chmod +x "$bin/jq"; }
need yq || { fetch "https://github.com/mikefarah/yq/releases/download/v4.55.1/yq_linux_${arch}" "$sha_yq" "$bin/yq"; chmod +x "$bin/yq"; }
need just || {
  fetch "https://github.com/casey/just/releases/download/1.60.0/just-1.60.0-${just_arch}-unknown-linux-musl.tar.gz" "$sha_just" "$tmp/just.tgz"
  tar -xzf "$tmp/just.tgz" -C "$tmp" just && install -m 0755 "$tmp/just" "$bin/just"
}
# app-test --phase runtime reuses the static render of the app (kustomize build --enable-helm). Same
# versions as .github/workflows/v1-contract.yaml; sha256 from the official checksum files.
need kustomize || {
  fetch https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv5.8.1/kustomize_v5.8.1_linux_$arch.tar.gz $sha_kustomize "$tmp/kustomize.tgz"
  tar -xzf "$tmp/kustomize.tgz" -C "$tmp" kustomize && install -m 0755 "$tmp/kustomize" "$bin/kustomize"
}
need helm || {
  fetch https://get.helm.sh/helm-v4.3.0-linux-$arch.tar.gz $sha_helm "$tmp/helm.tgz"
  tar -xzf "$tmp/helm.tgz" -C "$tmp" linux-$arch/helm && install -m 0755 "$tmp/linux-$arch/helm" "$bin/helm"
}
# The loop guards of post-merge-verify.sh call gh (revert_attempted, is_revert). Without it they are
# GUARD_UNKNOWN and fail safe to ESCALATE: no automatic revert any more (seen in the PLT-398 dry-run drill).
need gh || {
  fetch https://github.com/cli/cli/releases/download/v2.103.3/gh_2.103.3_linux_$arch.tar.gz $sha_gh "$tmp/gh.tgz"
  tar -xzf "$tmp/gh.tgz" -C "$tmp" gh_2.103.3_linux_$arch/bin/gh && install -m 0755 "$tmp/gh_2.103.3_linux_$arch/bin/gh" "$bin/gh"
}
echo "CI_TOOLS=READY bin=$bin"
