#!/usr/bin/env bash
# PLT-654 : preuve RUNTIME du contrat scale-to-zero KEDA (tranche restante du ticket).
#
# Le script `scripts/keda-scale-to-zero-proof.sh` est exerce avec un `kubectl-ro.sh` injecte
# (KUBECTL_RO_SCRIPT) et un `curl` factice : aucun cluster, aucun reseau, aucun jeton, aucune
# ecriture dans le depot (mktemp), aucun port fixe.
#
# Le contrat verifie :
#   - l'inscription du test dans la porte locale et dans la liste de la CI ;
#   - la lecture seule : seuls des `get` passent par kubectl-ro, jamais d'ecriture ;
#   - hors fenetre de sauvegarde et sans trafic : les deux workloads KEDA sont a zero (PASS) ;
#   - dans la fenetre de sauvegarde : le workload qui monte un volume reste leve (PASS) ;
#   - fenetre ouverte et aucun trafic : le workload qui monte un volume doit rester leve (FAIL
#     s'il dort, la fenetre l'emporte sur Active=False) ;
#   - un replica present mais pas pret : FAIL (un pod Pending ne vaut pas un poste tenu) ;
#   - un workload leve alors que rien ne le demande : FAIL ;
#   - un ScaledObject non Ready, un contrat faux (minReplicaCount, cooldown) : FAIL ;
#   - une fenetre de sauvegarde hors UTC : FAIL (le script ne lit que l'UTC) ;
#   - aucun ScaledObject dans le namespace : FAIL ;
#   - acces cluster refuse : BLOCKED (absence de preuve n'est pas un defaut) ;
#   - sans --wake-url : le reveil n'est pas prouve, le verdict global est BLOCKED, jamais PASS ;
#   - le reveil sur la premiere requete : tous les workloads qui dormaient passent a >= 1
#     replica prete (PASS) ;
#   - un reveil partiel (un workload dort encore) : FAIL, le contrat n'est pas prouve ;
#   - une URL par chemin (option repeatable) : le reveil couvre tous les workloads (PASS) ;
#   - un curl expire alors que le reveil est observe : le reveil reste prouve (PASS) ;
#   - une requete qui n'atteint pas l'app (connexion refusee) : FAIL ;
#   - une lecture Kubernetes en echec pendant le reveil : BLOCKED (pas FAIL) ;
#   - un cooldown en cours (Active=False, replica levee, transition Active recente) : PASS,
#     le cluster est sain, la remise a zero est encore en attente ;
#   - un cooldown ecoule (transition Active plus ancienne que le cooldownPeriod) : FAIL ;
#   - un pod en cours de terminaison pendant le cooldown : PASS (status.replicas le compte
#     encore, il n'est pas pret) ;
#   - une URL de reveil qui porte un jeton (query ou fragment) : le jeton ne sort jamais,
#     ni dans la sortie, ni dans le message d'usage invalide.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/keda-scale-to-zero-proof.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/keda-scale-to-zero-proof.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fixtures="$tmp/fixtures"
mkdir -p "$fixtures"

fail() {
  echo "KEDA_SCALE_TO_ZERO_PROOF_TEST=FAIL $*" >&2
  exit 1
}

expect_rc() { [[ "$RC" -eq "$1" ]] || fail "$2 : rc attendu $1, obtenu $RC : $(cat "$tmp/out") [appels : $(cat "$tmp/ro.log" 2>/dev/null)]"; }
expect_check() { grep -q "^CHECK $1 $2" "$tmp/out" || fail "check $1 $2 absent : $(cat "$tmp/out")"; }
expect_verdict() { grep -q "^KEDA_SCALE_TO_ZERO_PROOF=$1$" "$tmp/out" || fail "verdict $1 absent : $(cat "$tmp/out")"; }
expect_no_check() {
  if grep -q "^CHECK $1 " "$tmp/out"; then fail "check $1 annonce a tort : $(cat "$tmp/out")"; fi
}
expect_no_secret() { # <marqueur> : le marqueur ne doit apparaitre ni dans out ni dans err
  local hits
  hits="$(grep -h "$1" "$tmp/out" "$tmp/err" 2>/dev/null | sed -E "s/$1/<marqueur>/g" || true)"
  [[ -z "$hits" ]] || fail "jeton recopie dans la sortie : $hits"
}

[[ -f "$script" ]] || fail "script absent : scripts/keda-scale-to-zero-proof.sh"

# --- le test doit tourner dans la porte locale et dans la CI ------------------------
grep -qx 'tests/harness/keda-scale-to-zero-proof-test.sh' "$repo_root/scripts/check-bash-tests.list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"
grep -qx 'tests/harness/keda-scale-to-zero-proof-test.sh' "$repo_root/scripts/check-bash-tests-ci.list" ||
  fail "reason=not_in_ci_list file=scripts/check-bash-tests-ci.list"

# --- faux kubectl-ro.sh : sert les fixtures, journalise les appels -----------------
cat >"$tmp/kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"${FAKE_LOG:?}"
if [[ "${FAKE_SCENARIO:-}" == "broken" ]]; then
  echo "kubectl-ro: acces refuse (fixture)" >&2
  exit 2
fi
verb=""; res=""; name=""; ns=""; output=""
while (($#)); do
  case "$1" in
    --cluster) shift 2 ;;
    -n|--namespace) ns="${2:-}"; shift 2 ;;
    -o|--output) output="${2:-}"; shift 2 ;;
    -*) shift ;;
    *)
      if [[ -z "$verb" ]]; then verb="$1"
      elif [[ -z "$res" ]]; then res="$1"
      else name="$1"; fi
      shift ;;
  esac
done
[[ "$verb" == get ]] || { echo "verbe non read-only : $verb" >&2; exit 9; }
[[ "$output" == json ]] || { echo "sortie json demandee" >&2; exit 2; }
case "$res" in
  scaledobjects.keda.sh)
    [[ -f "${FAKE_FIXTURES}/scaledobjects.json" ]] || exit 2
    cat "${FAKE_FIXTURES}/scaledobjects.json" ;;
  deployment)
    # Scenario depfail : la lecture du Deployment echoue une fois la requete de reveil
    # partie (le fichier `woke` existe) : le reveil n'est pas observable.
    if [[ "${FAKE_SCENARIO:-}" == "depfail" && -f "${FAKE_FIXTURES}/woke" ]]; then
      echo "kubectl-ro: lecture du Deployment refusee (fixture)" >&2
      exit 2
    fi
    if [[ -f "${FAKE_FIXTURES}/woke" && -f "${FAKE_FIXTURES}/deployment-${name}-up.json" ]]; then
      cat "${FAKE_FIXTURES}/deployment-${name}-up.json"
    else
      [[ -f "${FAKE_FIXTURES}/deployment-${name}.json" ]] || exit 2
      cat "${FAKE_FIXTURES}/deployment-${name}.json"
    fi ;;
  *) echo "ressource inattendue : $res" >&2; exit 9 ;;
esac
SH
chmod +x "$tmp/kubectl-ro.sh"

# --- faux curl : repond un code HTTP et marque le reveil ----------------------------
# Le mode decrit ce que fait la cible : la requete part-elle, et quelle reponse revient.
cat >"$tmp/curl" <<'SH'
#!/usr/bin/env bash
echo "curl $*" >>"${FAKE_LOG:?}"
case "${FAKE_CURL_MODE:-ok}" in
  ok)
    : >"${FAKE_CURL_TOUCH:?}"
    printf '200' ;;
  expire)
    # La requete est partiee (le reveil est declenche) mais le proxy KEDA n'a pas repondu
    # dans le delai : curl sort en 28 et le code HTTP vaut 000.
    : >"${FAKE_CURL_TOUCH:?}"
    printf '000'
    exit 28 ;;
  refused)
    # La requete n'est jamais partiee : connexion refusee (curl 7).
    printf '000'
    exit 7 ;;
  error)
    : >"${FAKE_CURL_TOUCH:?}"
    printf '500' ;;
  *)
    printf '000'
    exit 7 ;;
esac
SH
chmod +x "$tmp/curl"

# --- fixtures ----------------------------------------------------------------------
# Les deux ScaledObjects de gpt-researcher : le backend (qui monte des volumes) porte la
# fenetre de sauvegarde, le frontend n'en porte pas.
active_condition() { # <status> [lastTransitionTime]
  local status=$1 ts=${2:-}
  if [[ -n "$ts" ]]; then
    printf '{"type":"Active","status":"%s","lastTransitionTime":"%s"}' "$status" "$ts"
  else
    printf '{"type":"Active","status":"%s"}' "$status"
  fi
}

write_sos() { # <ready_backend> <active_backend> <ready_frontend> <active_frontend> [min] [cooldown] [ts_backend] [ts_frontend]
  local min=${5:-0} cooldown=${6:-300} ts_backend=${7:-} ts_frontend=${8:-}
  local cond_backend cond_frontend
  cond_backend="$(active_condition "$2" "$ts_backend")"
  cond_frontend="$(active_condition "$4" "$ts_frontend")"
  cat >"$fixtures/scaledobjects.json" <<JSON
{"items":[
 {"apiVersion":"keda.sh/v1alpha1","kind":"ScaledObject","metadata":{"name":"gpt-researcher","namespace":"gpt-researcher"},
  "spec":{"scaleTargetRef":{"apiVersion":"apps/v1","kind":"Deployment","name":"gpt-researcher"},
          "minReplicaCount":$min,"maxReplicaCount":1,"cooldownPeriod":$cooldown,
          "triggers":[{"type":"external-push","metadata":{"scalerAddress":"keda-add-ons-http-external-scaler.keda:9090","interceptorRoute":"gpt-researcher"}},
                      {"type":"cron","metadata":{"timezone":"Etc/UTC","start":"50 1 * * *","end":"45 5 * * *","desiredReplicas":"1"}}]},
  "status":{"conditions":[{"type":"Ready","status":"$1"},$cond_backend]}},
 {"apiVersion":"keda.sh/v1alpha1","kind":"ScaledObject","metadata":{"name":"gptr-nextjs","namespace":"gpt-researcher"},
  "spec":{"scaleTargetRef":{"apiVersion":"apps/v1","kind":"Deployment","name":"gptr-nextjs"},
          "minReplicaCount":$min,"maxReplicaCount":1,"cooldownPeriod":$cooldown,
          "triggers":[{"type":"external-push","metadata":{"scalerAddress":"keda-add-ons-http-external-scaler.keda:9090","interceptorRoute":"gptr-nextjs"}}]},
  "status":{"conditions":[{"type":"Ready","status":"$3"},$cond_frontend]}}
]}
JSON
}

deployment() { # <name> <spec_replicas> <status_replicas> [suffix] [ready_replicas]
  local name=$1 spec=$2 status=$3 suffix=${4:-} ready=${5:-$3} file
  if [[ -n "$suffix" ]]; then file="$fixtures/deployment-$name-$suffix.json"; else file="$fixtures/deployment-$name.json"; fi
  cat >"$file" <<JSON
{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"$name","namespace":"gpt-researcher"},
 "spec":{"replicas":$spec},"status":{"replicas":$status,"readyReplicas":$ready}}
JSON
}

write_sos True False True False
deployment gpt-researcher 0 0
deployment gptr-nextjs 0 0

RC=0
CURL_MODE=ok
RETRY_DELAY=0
clear_up() { rm -f "$fixtures"/deployment-*-up.json; }
run() { # <scenario> <now> [args...]
  local scen=$1 now=$2
  shift 2
  : >"$tmp/ro.log"
  rm -f "$fixtures/woke"
  set +e
  PATH="$tmp:$PATH" FAKE_SCENARIO="$scen" FAKE_LOG="$tmp/ro.log" FAKE_FIXTURES="$fixtures" \
    FAKE_CURL_MODE="$CURL_MODE" FAKE_CURL_TOUCH="$fixtures/woke" KUBECTL_RO_SCRIPT="$tmp/kubectl-ro.sh" \
    KEDA_PROOF_NOW="$now" KEDA_PROOF_WAKE_RETRY_DELAY_SECONDS="$RETRY_DELAY" \
    bash "$script" --namespace gpt-researcher "$@" >"$tmp/out" 2>"$tmp/err"
  RC=$?
  set -e
}

# --- 1. Hors fenetre, sans trafic : les deux workloads sont a zero -------------------
run idle 2026-12-17T12:00:00Z
expect_check keda-so-present PASS
expect_check keda-so-ready-gpt-researcher PASS
expect_check keda-so-ready-gptr-nextjs PASS
expect_check keda-so-contract-gpt-researcher PASS
expect_check keda-so-contract-gptr-nextjs PASS
expect_check keda-window-gpt-researcher PASS
expect_check keda-zero-gpt-researcher PASS
expect_check keda-zero-gptr-nextjs PASS
# Le frontend ne porte pas de fenetre : aucune ligne de fenetre pour lui.
expect_no_check keda-window-gptr-nextjs
# Sans --wake-url le reveil n'est pas prouve : le verdict global est BLOCKED, jamais PASS.
expect_check keda-wake BLOCKED
expect_rc 2 "hors fenetre, sans trafic, reveil non prouve"
expect_verdict BLOCKED

# --- 2. Dans la fenetre de sauvegarde : le backend reste leve -----------------------
write_sos True True True False
deployment gpt-researcher 1 1
deployment gptr-nextjs 0 0
run window 2026-12-17T03:00:00Z
expect_check keda-window-gpt-researcher PASS
expect_check keda-zero-gpt-researcher PASS
expect_check keda-zero-gptr-nextjs PASS
expect_rc 2 "dans la fenetre de sauvegarde, reveil non prouve"
expect_verdict BLOCKED

# --- 3. Fenetre ouverte, aucun trafic, backend a zero : FAIL -----------------------
# La fenetre de sauvegarde l'emporte sur Active=False : sans pod, la sauvegarde ne copie
# pas le volume (PLT-601, PLT-187).
write_sos True False True False
deployment gpt-researcher 0 0
deployment gptr-nextjs 0 0
run window 2026-12-17T03:00:00Z
expect_check keda-window-gpt-researcher PASS
expect_check keda-zero-gpt-researcher FAIL
expect_rc 1 "fenetre ouverte et workload a zero"
expect_verdict FAIL

# --- 4. Un replica present mais pas pret : FAIL ------------------------------------
# status.replicas compte un pod Pending : le poste n'est pas tenu.
write_sos True True True False
deployment gpt-researcher 1 1 "" 0
deployment gptr-nextjs 0 0
run window 2026-12-17T03:00:00Z
expect_check keda-zero-gpt-researcher FAIL
expect_rc 1 "replica pending"
expect_verdict FAIL
deployment gpt-researcher 0 0

# --- 5. Un workload leve alors que rien ne le demande : FAIL -------------------------
write_sos True False True False
deployment gpt-researcher 1 1
deployment gptr-nextjs 0 0
run idle 2026-12-17T12:00:00Z
expect_rc 1 "workload leve sans trafic"
expect_check keda-zero-gpt-researcher FAIL
expect_check keda-zero-gptr-nextjs PASS
expect_verdict FAIL

# --- 6. Un ScaledObject non Ready : FAIL --------------------------------------------
write_sos False False True False
deployment gpt-researcher 0 0
deployment gptr-nextjs 0 0
run idle 2026-12-17T12:00:00Z
expect_rc 1 "ScaledObject non Ready"
expect_check keda-so-ready-gpt-researcher FAIL
expect_verdict FAIL

# --- 7. Un contrat faux (minReplicaCount) : FAIL -------------------------------------
write_sos True False True False 1
deployment gpt-researcher 0 0
deployment gptr-nextjs 0 0
run idle 2026-12-17T12:00:00Z
expect_rc 1 "minReplicaCount faux"
expect_check keda-so-contract-gpt-researcher FAIL
expect_verdict FAIL

# --- 8. Une fenetre de sauvegarde hors UTC : FAIL (le script ne lit que l'UTC) --------
cat >"$fixtures/scaledobjects.json" <<'JSON'
{"items":[
 {"apiVersion":"keda.sh/v1alpha1","kind":"ScaledObject","metadata":{"name":"gpt-researcher","namespace":"gpt-researcher"},
  "spec":{"scaleTargetRef":{"apiVersion":"apps/v1","kind":"Deployment","name":"gpt-researcher"},
          "minReplicaCount":0,"maxReplicaCount":1,"cooldownPeriod":300,
          "triggers":[{"type":"cron","metadata":{"timezone":"Europe/Paris","start":"50 1 * * *","end":"45 5 * * *","desiredReplicas":"1"}}]},
  "status":{"conditions":[{"type":"Ready","status":"True"},{"type":"Active","status":"False"}]}}
]}
JSON
deployment gpt-researcher 0 0
deployment gptr-nextjs 0 0
run idle 2026-12-17T12:00:00Z
expect_rc 1 "fenetre hors UTC"
expect_check keda-window-gpt-researcher FAIL
expect_verdict FAIL
write_sos True False True False

# --- 9. Aucun ScaledObject dans le namespace : FAIL ---------------------------------
echo '{"items":[]}' >"$fixtures/scaledobjects.json"
run idle 2026-12-17T12:00:00Z
expect_rc 1 "aucun ScaledObject"
expect_check keda-so-present FAIL
expect_verdict FAIL
write_sos True False True False

# --- 10. Acces cluster refuse : BLOCKED ----------------------------------------------
run broken 2026-12-17T12:00:00Z
expect_rc 2 "acces refuse"
expect_verdict BLOCKED

# --- 11. Reveil sur la premiere requete : tous les workloads dormants se reveilent ---
# Une URL ne touche qu'un chemin : le reveil n'est complet que si TOUS les workloads qui
# dormaient sont prets apres la requete.
write_sos True False True False
deployment gpt-researcher 0 0
deployment gptr-nextjs 0 0
clear_up
deployment gpt-researcher 1 1 up
deployment gptr-nextjs 1 1 up
run idle 2026-12-17T12:00:00Z --wake-url https://research.smadja.dev/ --wake-timeout 1
expect_rc 0 "reveil sur la premiere requete"
expect_check keda-wake PASS
expect_verdict PASS

# --- 12. Reveil partiel : un workload reste a zero : FAIL --------------------------
# '/' ne reveille que le frontend (InterceptorRoute `/`) : l'API n'est pas prouvee, le
# verdict global ne peut pas etre PASS.
clear_up
deployment gptr-nextjs 1 1 up
RETRY_DELAY=1
run idle 2026-12-17T12:00:00Z --wake-url https://research.smadja.dev/ --wake-timeout 1
expect_rc 1 "reveil partiel"
expect_check keda-wake FAIL
expect_verdict FAIL
RETRY_DELAY=0

# --- 13. Une URL par chemin (option repeatable) : le reveil couvre les deux ---------
clear_up
deployment gpt-researcher 1 1 up
deployment gptr-nextjs 1 1 up
run idle 2026-12-17T12:00:00Z --wake-url https://research.smadja.dev/ \
  --wake-url https://research.smadja.dev/docs --wake-timeout 1
expect_rc 0 "reveil complet avec une URL par chemin"
expect_check keda-wake PASS
expect_verdict PASS

# --- 14. Curl expire alors que le reveil est observe : le reveil reste prouve ------
# Le proxy KEDA tient la requete jusqu'a ce que la cible soit prete : la reponse peut
# expirer alors que le workload, lui, s'est bien revele. HTTP 000 ne doit pas ecraser
# l'observation du reveil.
CURL_MODE=expire
clear_up
deployment gpt-researcher 1 1 up
deployment gptr-nextjs 1 1 up
run idle 2026-12-17T12:00:00Z --wake-url https://research.smadja.dev/ --wake-timeout 1
expect_rc 0 "curl expire mais reveil observe"
expect_check keda-wake PASS
expect_verdict PASS
CURL_MODE=ok

# --- 15. Requete qui n'atteint pas l'app (connexion refusee) : FAIL -----------------
CURL_MODE=refused
clear_up
RETRY_DELAY=1
run idle 2026-12-17T12:00:00Z --wake-url https://research.smadja.dev/ --wake-timeout 1
expect_rc 1 "reveil refuse"
expect_check keda-wake FAIL
expect_verdict FAIL
RETRY_DELAY=0
CURL_MODE=ok

# --- 16. Lecture Kubernetes en echec pendant le reveil : BLOCKED ---------------------
# Une lecture en echec n'est pas une preuve d'absence de reveil : c'est un acces refuse.
write_sos True False True False
deployment gpt-researcher 0 0
deployment gptr-nextjs 0 0
run depfail 2026-12-17T12:00:00Z --wake-url https://research.smadja.dev/ --wake-timeout 1
expect_rc 2 "lecture en echec pendant le reveil"
expect_check keda-wake BLOCKED
expect_verdict BLOCKED

# --- 17. Lecture seule : que des `get` ----------------------------------------------
run idle 2026-12-17T12:00:00Z
grep -Ev '^(get |curl )' "$tmp/ro.log" >"$tmp/ro.other" || true
if [[ -s "$tmp/ro.other" ]]; then
  fail "appel non read-only : $(cat "$tmp/ro.other")"
fi
grep -q 'get scaledobjects.keda.sh' "$tmp/ro.log" || fail "ScaledObjects jamais demandes"
grep -q 'get deployment' "$tmp/ro.log" || fail "Deployments cibles jamais demandes"

# --- 18. Usage invalide refuse avant tout appel -------------------------------------
: >"$tmp/ro.log"
set +e
PATH="$tmp:$PATH" FAKE_LOG="$tmp/ro.log" FAKE_FIXTURES="$fixtures" KUBECTL_RO_SCRIPT="$tmp/kubectl-ro.sh" \
  bash "$script" --bogus >"$tmp/out" 2>"$tmp/err"
RC=$?
set -e
expect_rc 2 "usage invalide"
[[ ! -s "$tmp/ro.log" ]] || fail "usage invalide a atteint kubectl-ro"

# --- 19. Cooldown en cours : Active=False, mais le cooldown n'est pas ecoule ---------
# Pendant le cooldownPeriod, Active est deja False alors que le Deployment garde
# legitimement son replica : c'est un cluster sain, pas un retard de mise a zero.
write_sos True False True False 0 300 "2026-12-17T11:59:30Z" "2026-12-17T11:59:30Z"
deployment gpt-researcher 1 1
deployment gptr-nextjs 0 0
run idle 2026-12-17T12:00:00Z
expect_check keda-zero-gpt-researcher PASS
expect_check keda-zero-gptr-nextjs PASS
expect_rc 2 "cooldown en cours, reveil non prouve"
expect_verdict BLOCKED

# --- 20. Cooldown ecoule : la remise a zero est due, le replica restant est un echec --
write_sos True False True False 0 300 "2026-12-17T11:50:00Z" "2026-12-17T11:59:30Z"
deployment gpt-researcher 1 1
deployment gptr-nextjs 0 0
run idle 2026-12-17T12:00:00Z
expect_check keda-zero-gpt-researcher FAIL
expect_check keda-zero-gptr-nextjs PASS
expect_rc 1 "cooldown ecoule"
expect_verdict FAIL

# --- 21. Pod en cours de terminaison pendant le cooldown ----------------------------
# status.replicas compte encore un pod qui se termine, il n'est pas pret : pendant le
# cooldown, ce n'est pas un echec du contrat scale-to-zero.
write_sos True False True False 0 300 "2026-12-17T11:59:30Z"
deployment gpt-researcher 1 1 "" 0
deployment gptr-nextjs 0 0
run idle 2026-12-17T12:00:00Z
expect_check keda-zero-gpt-researcher PASS
expect_rc 2 "pod en terminaison pendant le cooldown, reveil non prouve"
expect_verdict BLOCKED

# --- 22. Une URL qui porte un jeton ne sort jamais ----------------------------------
# Ni le fragment ni la query ne doivent apparaitre dans la sortie du controle : un
# jeton recopie atterrit dans les journaux, puis dans un commentaire de PR.
write_sos True False True False
deployment gpt-researcher 0 0
deployment gptr-nextjs 0 0
clear_up
deployment gpt-researcher 1 1 up
deployment gptr-nextjs 1 1 up
run idle 2026-12-17T12:00:00Z --wake-url 'https://research.smadja.dev/#access_token=SECRETVALUE' --wake-timeout 1
expect_check keda-wake PASS
expect_no_secret SECRETVALUE

# --- 23. Idem avec le jeton dans la query -------------------------------------------
run idle 2026-12-17T12:00:00Z --wake-url 'https://research.smadja.dev/?access_token=SECRETVALUE' --wake-timeout 1
expect_check keda-wake PASS
expect_no_secret SECRETVALUE

# --- 24. Une URL invalide qui porte un jeton n'est pas recopiée non plus ------------
run idle 2026-12-17T12:00:00Z --wake-url 'ftp://research.smadja.dev/#access_token=SECRETVALUE'
expect_rc 2 "wake-url invalide"
expect_no_secret SECRETVALUE
run idle 2026-12-17T12:00:00Z --wake-url 'ftp://research.smadja.dev/?access_token=SECRETVALUE'
expect_rc 2 "wake-url invalide"
expect_no_secret SECRETVALUE

echo "KEDA_SCALE_TO_ZERO_PROOF_TEST=PASS scenarios idle/window/fenetre-zero/pending/leve/non-ready/contrat/hors-utc/absent/refus/reveil/reveil-partiel/reveil-url-par-chemin/reveil-curl-expire/reveil-lecture-refusee/cooldown-en-cours/cooldown-ecoule/pod-en-terminaison/url-sans-jeton"
