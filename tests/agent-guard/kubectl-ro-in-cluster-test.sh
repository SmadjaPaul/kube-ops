#!/usr/bin/env bash
# Mode in-cluster de scripts/kubectl-ro.sh (PLT-390 lot 3) et lecture ntfy de post-merge-notify.sh.
# Faux kubectl/curl, faux jeton ServiceAccount : aucun cluster, aucun Doppler.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/kubectl-ro-incluster.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
FAIL=0
ok() { echo "ok   - $1"; }
ko() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
mkdir -p "$WORK/bin" "$WORK/sa"
echo faketoken >"$WORK/sa/token"
echo fakeca >"$WORK/sa/ca.crt"
# Fausse préflight qui échoue si elle est appelée : le mode in-cluster ne doit jamais toucher Doppler.
mkdir -p "$WORK/scripts/lib"
cp "$ROOT/scripts/kubectl-ro.sh" "$WORK/scripts/"
cp "$ROOT/scripts/lib/in-cluster-kubeconfig.sh" "$WORK/scripts/lib/"
cat >"$WORK/scripts/lib/kube-preflight.sh" <<'SH'
# Meme choix d'outil que la vraie preflight (scripts/lib/kube-preflight.sh) : sha256sum
# quand il existe, shasum sinon (macOS). Le runner CI n'a pas forcement perl.
_kube_access_sha256_stream() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | awk '{print $1}'; else shasum -a 256 | awk '{print $1}'; fi
}
kube_access_cleanup() { :; }
require_kube_access() { echo "PREFLIGHT_CALLED" >>"$WORK_LOG"; return 2; }
SH
cat >"$WORK/bin/kubectl" <<'SH'
#!/usr/bin/env bash
echo "kubectl KUBECONFIG=${KUBECONFIG:-unset} $*" >>"$WORK_LOG"
[[ -n ${KUBECONFIG:-} && -f $KUBECONFIG ]] && cp "$KUBECONFIG" "$WORK_LAST_KCFG"
if [[ "$*" == *"get secret"* && -n ${FAKE_SECRET_FAILS:-} ]]; then
  echo x >>"$WORK_LOG.secret"
  (( $(wc -l <"$WORK_LOG.secret") > FAKE_SECRET_FAILS )) || { echo "${FAKE_SECRET_ERR:-dial tcp: i/o timeout}" >&2; exit 1; }
fi
case "$*" in
  *"auth whoami"*) [[ -n ${FAKE_WHOAMI_FAIL:-} ]] && { echo "selfsubjectreviews forbidden" >&2; exit 1; }
                  printf '%s' "${FAKE_WHO:-system:serviceaccount:arc-runners-kube-ops:kube-ops-post-merge}" ;;
  *"get secret alertmanager-ntfy-url"*|*"-n arc-runners-oke get secret ntfy-publish-url"*) printf '%s' "$(printf 'https://ntfy.example/secret-topic-123%s' "${FAKE_NTFY_QUERY:-}" | base64)" ;;
  *) echo "KUBECTL_OK $*" ;;
esac
SH
cat >"$WORK/bin/curl" <<'SH'
#!/usr/bin/env bash
cat >"$WORK_CURL_STDIN"; echo "curl-args: $*" >>"$WORK_LOG"
out=""; prev=""; for a in "$@"; do [[ $prev == -o ]] && out=$a; prev=$a; done
if [[ -n ${FAKE_NTFY_CODE:-} ]]; then [[ -n $out ]] && echo '{"code":40001,"error":"invalid request"}' >"$out"; printf '%s' "$FAKE_NTFY_CODE"
else printf '200'; fi
SH
chmod +x "$WORK/bin/kubectl" "$WORK/bin/curl"
export WORK_LAST_KCFG="$WORK/last-kcfg" WORK_LOG="$WORK/log" WORK_CURL_STDIN="$WORK/curl-stdin"; : >"$WORK_LOG"
run() { env PATH="$WORK/bin:$PATH" KUBECONFIG=/ambient/kubeconfig KUBECTL_RO_IN_CLUSTER=1 KUBECTL_RO_SA_DIR="$WORK/sa" "$@" ; }
# post-merge-notify.sh enregistre l'URL ntfy comme secret masque de GitHub Actions
# (::add-mask::) quand GITHUB_ACTIONS est pose : cette directive est le seul canal ou
# l'URL peut apparaitre, le runner ne la sort jamais dans le log. Le test fixe
# GITHUB_ACTIONS pour que ses assertions ne dependent pas de l'environnement du runner,
# et couvre le chemin masque a part.
notify() { env GITHUB_ACTIONS= PATH="$WORK/bin:$PATH" KUBECONFIG=/ambient/kubeconfig KUBECTL_RO_IN_CLUSTER=1 KUBECTL_RO_SA_DIR="$WORK/sa" "$@" ; }

out=$(run bash "$WORK/scripts/kubectl-ro.sh" get pods -n media 2>&1); rc=$?
[[ $rc -eq 0 && $out == *"get pods -n media"* ]] && ok "in-cluster get passes" || ko "in-cluster get (rc=$rc): $out"
grep -q PREFLIGHT_CALLED "$WORK_LOG" && ko "preflight/Doppler called in in-cluster mode" || ok "no Doppler preflight"
grep -q 'KUBECONFIG=/ambient' "$WORK_LOG" && ko "ambient KUBECONFIG leaked" || ok "ambient KUBECONFIG unset"
grep -q "tokenFile: $WORK/sa/token" "$WORK_LAST_KCFG" && grep -q "certificate-authority: $WORK/sa/ca.crt" "$WORK_LAST_KCFG" && ok "explicit in-cluster kubeconfig (tokenFile)" || ko "in-cluster kubeconfig not used"
grep -q faketoken "$WORK_LAST_KCFG" && ko "token value copied into kubeconfig" || ok "token value never copied"
out=$(FAKE_WHO=system:serviceaccount:agent-operator:agent-operator run bash "$WORK/scripts/kubectl-ro.sh" get pods 2>&1); rc=$?
[[ $rc -ne 0 && $out == *"seule system:serviceaccount:arc-runners-kube-ops:kube-ops-post-merge"* ]] && ok "other identity refused" || ko "other identity accepted (rc=$rc)"
out=$(run bash "$WORK/scripts/kubectl-ro.sh" get secret x -o yaml 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok "Secret content still refused" || ko "secret -o yaml accepted"
out=$(env PATH="$WORK/bin:$PATH" KUBECTL_RO_IN_CLUSTER=1 KUBECTL_RO_SA_DIR="$WORK/nosa" bash "$WORK/scripts/kubectl-ro.sh" get pods 2>&1); rc=$?
[[ $rc -ne 0 && $out == *"hors pod"* ]] && ok "outside a pod: refused, no fallback" || ko "no token accepted (rc=$rc)"
out=$(run bash "$WORK/scripts/kubectl-ro.sh" --cluster oracle-a1 get pods 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok "oracle-a1 refused in-cluster" || ko "oracle-a1 accepted"

# OKE runner (PLT-407): KUBECTL_RO_IN_CLUSTER_CLUSTER=oracle-a1 reads oracle-a1 only, with its own identity.
OKE_WHO=system:serviceaccount:arc-runners-oke:kube-ops-post-merge-oke
out=$(FAKE_WHO=$OKE_WHO run env KUBECTL_RO_IN_CLUSTER_CLUSTER=oracle-a1 bash "$WORK/scripts/kubectl-ro.sh" --cluster oracle-a1 get pods -n whoami 2>&1); rc=$?
[[ $rc -eq 0 && $out == *"get pods -n whoami"* ]] && ok "OKE pod reads oracle-a1 with its own identity" || ko "OKE in-cluster (rc=$rc): $out"
out=$(FAKE_WHO=$OKE_WHO run env KUBECTL_RO_IN_CLUSTER_CLUSTER=oracle-a1 bash "$WORK/scripts/kubectl-ro.sh" get pods 2>&1); rc=$?
[[ $rc -ne 0 && $out == *"ne lit que oracle-a1"* ]] && ok "OKE pod refuses homelab" || ko "OKE pod read homelab (rc=$rc): $out"
out=$(FAKE_WHO=system:serviceaccount:arc-runners-kube-ops:kube-ops-post-merge run env KUBECTL_RO_IN_CLUSTER_CLUSTER=oracle-a1 bash "$WORK/scripts/kubectl-ro.sh" --cluster oracle-a1 get pods 2>&1); rc=$?
[[ $rc -ne 0 && $out == *"seule $OKE_WHO"* ]] && ok "OKE pod refuses the homelab identity" || ko "OKE pod accepted homelab identity (rc=$rc)"
out=$(run bash "$WORK/scripts/kubectl-ro.sh" --cluster oracle-a1 get pods 2>&1); rc=$?
[[ $rc -ne 0 && $out == *"ne lit que homelab"* ]] && ok "homelab pod refuses oracle-a1" || ko "homelab pod read oracle-a1 (rc=$rc)"
out=$(run env KUBECTL_RO_IN_CLUSTER_CLUSTER=mars bash "$WORK/scripts/kubectl-ro.sh" get pods 2>&1); rc=$?
[[ $rc -ne 0 && $out == *"inconnu"* ]] && ok "unknown pod cluster refused" || ko "unknown pod cluster (rc=$rc)"
out=$(notify env PM_NTFY_SECRET_NS=arc-runners-oke PM_NTFY_SECRET_NAME=ntfy-publish-url bash "$ROOT/scripts/post-merge-notify.sh" "t" high "m" 2>&1); rc=$?
[[ $rc -eq 0 && $out == *"NOTIFY=SENT"* ]] && ok "OKE notify reads its own Secret" || ko "OKE notify (rc=$rc): $out"

# ntfy: URL read from the Secret, passed by curl config on stdin, never printed or in arguments.
: >"$WORK_LOG"
out=$(notify bash "$ROOT/scripts/post-merge-notify.sh" "t" high "m" 2>&1); rc=$?
[[ $rc -eq 0 && $out == *"NOTIFY=SENT"* ]] && ok "notify sent" || ko "notify (rc=$rc): $out"
[[ $out != *secret-topic-123* ]] && ok "URL not printed" || ko "URL printed"
grep -q 'secret-topic-123' "$WORK_LOG" && ko "URL in arguments/log" || ok "URL not in arguments"
grep -q 'secret-topic-123' "$WORK_CURL_STDIN" && ok "URL given on stdin" || ko "URL missing from curl stdin"
# GitHub Actions : le runner masque l'URL par une directive ::add-mask::, seul canal ou
# l'URL peut apparaitre ; elle ne sort jamais dans le log.
out=$(notify env GITHUB_ACTIONS=1 bash "$ROOT/scripts/post-merge-notify.sh" "t" high "m" 2>&1); rc=$?
[[ $rc -eq 0 && $out == *"NOTIFY=SENT"* && $out == *"::add-mask::https://ntfy.example/secret-topic-123"* ]] && ok "GitHub Actions: URL masked by the runner" || ko "GitHub Actions mask (rc=$rc): $out"
masked=$(sed 's/^::add-mask::.*$//' <<<"$out")
[[ $masked != *secret-topic-123* ]] && ok "GitHub Actions: URL only in the mask directive" || ko "GitHub Actions: URL outside the mask directive: $masked"
# whoami unavailable: identity from the ServiceAccount token `sub` claim; another `sub` is still refused.
jwt() { printf '{"alg":"RS256"}' | base64 | tr -d '=\n' ; printf '.'; printf '{"sub":"%s"}' "$1" | base64 | tr -d '=\n' | tr '/+' '_-'; printf '.sig'; }
jwt system:serviceaccount:arc-runners-kube-ops:kube-ops-post-merge >"$WORK/sa/token"
out=$(FAKE_WHOAMI_FAIL=1 run bash "$WORK/scripts/kubectl-ro.sh" get pods -n media 2>&1); rc=$?
[[ $rc -eq 0 && $out == *"identité lue du jeton"* ]] && ok "whoami fallback to token sub" || ko "whoami fallback (rc=$rc): $out"
jwt system:serviceaccount:agent-operator:agent-operator >"$WORK/sa/token"
out=$(FAKE_WHOAMI_FAIL=1 run bash "$WORK/scripts/kubectl-ro.sh" get pods 2>&1); rc=$?
[[ $rc -ne 0 && $out == *"selfsubjectreviews forbidden"* ]] && ok "fallback: other sub refused, whoami error shown" || ko "fallback other sub (rc=$rc): $out"
echo faketoken >"$WORK/sa/token"
# ntfy URL during an API outage: retried, bounded; a refusal is final; the URL is never printed.
reads() { wc -l <"$WORK_LOG.secret" | tr -d ' '; }
rm -f "$WORK_LOG.secret"; out=$(PM_NTFY_RETRY_DELAY=0 FAKE_SECRET_FAILS=2 notify bash "$ROOT/scripts/post-merge-notify.sh" "t" high "m" 2>&1); rc=$?
[[ $rc -eq 0 && $out == *"NOTIFY=SENT"* && $(reads) == 3 && $out != *secret-topic* ]] && ok "ntfy URL retried until the API is back" || ko "ntfy retry (rc=$rc, reads=$(reads)): $out"
rm -f "$WORK_LOG.secret"; out=$(PM_NTFY_MAX_WAIT=1 PM_NTFY_RETRY_DELAY=0.3 FAKE_SECRET_FAILS=999 notify bash "$ROOT/scripts/post-merge-notify.sh" "t" high "m" 2>&1); rc=$?
[[ $rc -eq 2 && $out == *"ntfy_secret_unreadable"* && $(reads) -ge 2 ]] && ok "ntfy retry is bounded" || ko "ntfy bounded (rc=$rc, reads=$(reads)): $out"
rm -f "$WORK_LOG.secret"; out=$(PM_NTFY_RETRY_DELAY=0 FAKE_SECRET_FAILS=999 FAKE_SECRET_ERR='Error from server (Forbidden)' notify bash "$ROOT/scripts/post-merge-notify.sh" "t" high "m" 2>&1); rc=$?
[[ $rc -eq 2 && $(reads) == 1 ]] && ok "ntfy refusal is final" || ko "ntfy refusal retried (rc=$rc, reads=$(reads)): $out"
# ntfy: query string (Alertmanager template) stripped; refusal reports HTTP code and ntfy error, never the URL.
out=$(FAKE_NTFY_QUERY='?template=alertmanager' notify bash "$ROOT/scripts/post-merge-notify.sh" "t" high "m" 2>&1); rc=$?
[[ $rc -eq 0 ]] && ! grep -q template "$WORK_CURL_STDIN" && ok "ntfy query stripped" || ko "ntfy query (rc=$rc)"
out=$(FAKE_NTFY_CODE=400 notify bash "$ROOT/scripts/post-merge-notify.sh" "t" high "m" 2>&1); rc=$?
[[ $rc -eq 2 && $out == *"http=400 error=invalid request"* && $out != *secret-topic* ]] && ok "ntfy refusal explained" || ko "ntfy refusal (rc=$rc): $out"
echo "kubectl-ro in-cluster test: $([[ $FAIL -eq 0 ]] && echo PASS || echo "FAIL ($FAIL)")"
exit "$FAIL"
