#!/usr/bin/env bash
# Preuve RUNTIME : une app KEDA dort a zero hors de la fenetre de sauvegarde et se reveille
# sur la premiere requete (PLT-654, tranche restante : la preuve etait encore a faire).
#
# Usage : bash scripts/keda-scale-to-zero-proof.sh --namespace NS [--cluster homelab|oracle-a1]
#         [--wake-url URL] [--wake-timeout SECONDES]
#
# Lecture seule (scripts/kubectl-ro.sh, identite agent-operator, aucun Secret) :
#   - les ScaledObjects du namespace : Ready, Active, minReplicaCount, cooldownPeriod, triggers ;
#   - les Deployments cibles : replicas voulues et observees.
#
# L'etat attendu est deduit de l'etat observe, jamais suppose :
#   - un ScaledObject Active (trafic en cours) doit tenir au moins un replica pret ;
#   - un ScaledObject dont la fenetre de sauvegarde est ouverte (declencheur `cron`) doit
#     lui aussi tenir au moins un replica pret : Velero et Longhorn ne copient pas un volume
#     sans pod (PLT-601, PLT-187) ; la fenetre ouverte l'emporte sur `Active=False` ;
#   - sinon le workload doit etre a zero (aucun pod du tout).
# Un replica compte mais pas pret (pod Pending) ne tient pas le poste : c'est un echec.
# La fenetre est lue dans le ScaledObject lui-meme (declencheur `cron`), en UTC only : une
# fenetre dans un autre fuseau est un echec, pas une fenetre illisible.
# Le cooldownPeriod est le delai que KEDA attend, apres le dernier declenchement actif,
# avant de ramener la charge a zero : pendant cette fenetre `Active` est deja False alors
# que le Deployment garde legitimement son replica. L'etat observe est donc compare au
# cooldown (transition Active lue dans le ScaledObject), pas a `Active` seul : sans cela,
# un cluster sain serait declare en echec.
#
# `--wake-url` : apres les controles, une requete HTTP par URL publique de l'app ; le script
# verifie ensuite que TOUS les workloads qui dormaient sont releves et prets. Une URL ne
# reveille que les workloads dont le chemin passe par leur InterceptorRoute : `/` reveille le
# frontend, `/api` reveille l'API. L'option est donc repeatable : une URL par chemin pour
# couvrir tous les workloads. Un reveil partiel (un workload dort encore) ne prouve pas le
# contrat : FAIL, jamais PASS.
# La reponse HTTP est une preuve accessoire : le proxy KEDA tient la requete jusqu'a ce que
# la cible soit prete, donc une reponse peut expirer alors que le reveil, lui, a bien eu
# lieu. Un curl expire (rc 28) n'ecrase donc pas un reveil observe ; en revanche une
# requete qui n'atteint pas l'app (connexion refusee) ne prouve aucun reveil.
# Sans `--wake-url`, le reveil sur la premiere requete n'est pas prouve : le verdict global
# est alors BLOCKED, jamais PASS (un controle non lance n'est pas un PASS).
# Une URL de reveil qui porte un jeton (query ou fragment) ne sort jamais brute : seul le
# libelle sans query ni fragment est journalise, et il passe par le redacteur.
#
# Sortie : CHECK keda-<id> PASS|FAIL|BLOCKED <raison> puis
# KEDA_SCALE_TO_ZERO_PROOF=PASS|FAIL|BLOCKED (code 0, 1, 2).
# Variables d'environnement (bac a sable de test) : KEDA_PROOF_NOW (YYYY-MM-DDTHH:MM:SSZ,
# horloge), KEDA_PROOF_WAKE_RETRY_DELAY_SECONDS (attente entre deux lectures du reveil).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/kube-read.sh
source "$HERE/lib/kube-read.sh"
# shellcheck source=lib/output-mode.sh
source "$HERE/lib/output-mode.sh"

namespace=""
cluster=""
wake_urls=()
wake_timeout=600

usage() {
  echo "usage: keda-scale-to-zero-proof.sh --namespace NS [--cluster homelab|oracle-a1] [--wake-url URL]... [--wake-timeout S]" >&2
  exit 2
}
die() { # <raison> : BLOQUE, jamais un FAIL
  echo "keda-scale-to-zero-proof: $*" >&2
  echo "KEDA_SCALE_TO_ZERO_PROOF=BLOCKED"
  exit 2
}

# Le libelle d'une URL de reveil ne sort jamais brute : ni la query ni le fragment (un
# jeton peut y etre porte), et le reste passe par le redacteur du depot.
url_label() { # <url> : sans la query ni le fragment, rien de signe dans la sortie
  local u=$1
  u="${u%%\?*}" # sans la query
  u="${u%%#*}" # sans le fragment
  printf '%s' "$u" | sanitize_line
}

while (($#)); do
  case "$1" in
    --namespace) [[ $# -ge 2 ]] || usage; namespace=$2; shift 2 ;;
    --cluster) [[ $# -ge 2 ]] || usage; cluster=$2; shift 2 ;;
    --wake-url)
      [[ $# -ge 2 ]] || usage
      [[ "$2" == http://* || "$2" == https://* ]] || die "--wake-url invalide: $(url_label "$2")"
      wake_urls+=("$2")
      shift 2 ;;
    --wake-timeout) [[ $# -ge 2 ]] || usage; wake_timeout=$2; shift 2 ;;
    *) usage ;;
  esac
done

[[ -n "$namespace" ]] || usage
[[ "$namespace" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "namespace invalide: $namespace"
case "$cluster" in
  "") ;;
  homelab | oracle-a1) export KUBECTL_RO_CLUSTER="$cluster" ;;
  *) die "cluster inconnu: $cluster (homelab|oracle-a1)" ;;
esac
[[ "$wake_timeout" =~ ^[0-9]+$ ]] || die "--wake-timeout invalide: $wake_timeout"
if ((wake_timeout < 1 || wake_timeout > 3600)); then die "--wake-timeout hors bornes: $wake_timeout"; fi
command -v jq >/dev/null || die "jq absent"

failures=0
blocked=0
check() { # <id> <PASS|FAIL|BLOCKED> <raison>
  printf 'CHECK %s %s %s\n' "$1" "$2" "$3"
  case "$2" in
    FAIL) failures=$((failures + 1)) ;;
    BLOCKED) blocked=$((blocked + 1)) ;;
  esac
}

# Un horodatage RFC3339 en secondes UTC ; vide si l'horodatage est illisible (absent du
# ScaledObject, ou horloge illisible dans le bac a sable).
to_epoch() { # <rfc3339> : epoch UTC, ou vide
  local t=$1 e
  [[ -n "$t" ]] || return 0
  t="${t%%.*}" # sans la fraction de seconde
  e="$(date -u -d "$t" +%s 2>/dev/null || true)"
  if [[ ! "$e" =~ ^[0-9]+$ ]]; then
    e="$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$t" +%s 2>/dev/null || true)"
  fi
  [[ "$e" =~ ^[0-9]+$ ]] || e=""
  printf '%s' "$e"
}

work="$(mktemp -d "${TMPDIR:-/tmp}/keda-scale-to-zero-proof.XXXXXX")"
trap 'rm -rf "$work"' EXIT
kro_session_begin "$work" # un seul preflight pour toutes les lectures

# --- les ScaledObjects du namespace --------------------------------------------------
if ! so_json="$(kro get scaledobjects.keda.sh -n "$namespace" -o json 2>"$work/so.err")"; then
  reason="$(head -1 "$work/so.err" | sanitize_line)"
  check keda-so-present BLOCKED "lecture des ScaledObjects impossible : ${reason:-acces cluster}"
  echo "KEDA_SCALE_TO_ZERO_PROOF=BLOCKED"
  exit 2
fi
if ! jq -e '.items | type == "array"' >/dev/null <<<"$so_json"; then
  check keda-so-present BLOCKED "reponse illisible (ce n'est pas une liste de ScaledObjects)"
  echo "KEDA_SCALE_TO_ZERO_PROOF=BLOCKED"
  exit 2
fi

count="$(jq -r '.items | length' <<<"$so_json")"
if ((count == 0)); then
  check keda-so-present FAIL "aucun ScaledObject dans le namespace $namespace"
  echo "KEDA_SCALE_TO_ZERO_PROOF=FAIL"
  exit 1
fi
check keda-so-present PASS "$count ScaledObject(s) dans le namespace $namespace"

# --- l'horloge : UTC, ou une horloge de bac a sable ----------------------------------
now_text="${KEDA_PROOF_NOW:-}"
if [[ -n "$now_text" ]]; then
  [[ "$now_text" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
    die "KEDA_PROOF_NOW invalide: $now_text (YYYY-MM-DDTHH:MM:SSZ)"
  now_hm=$((10#${now_text:11:2} * 60 + 10#${now_text:14:2}))
  now_label="$now_text"
else
  now_clock="$(date -u +%H:%M)"
  now_hm=$((10#${now_clock:0:2} * 60 + 10#${now_clock:3:2}))
  now_label="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
fi
# La meme horloge en secondes : le cooldown est une duree, il se compare a une duree.
if [[ -n "$now_text" ]]; then
  now_epoch="$(to_epoch "$now_text")"
else
  now_epoch="$(date -u +%s)"
fi

# --- un Deployment cible : replicas voulues et observees ------------------------------
target_replicas() { # <nom du Deployment> : "<voulu> <pods observes> <replicas pretes>"
  # `status.replicas` compte les pods non termines, y compris un pod Pending : le poste
  # n'est tenu que si un replica est pret (`status.readyReplicas`).
  local target=$1 dep wanted observed ready
  if ! dep="$(kro get deployment "$target" -n "$namespace" -o json 2>"$work/dep.err")"; then
    echo "ERR $(head -1 "$work/dep.err" | sanitize_line)"
    return 1
  fi
  wanted="$(jq -r '.spec.replicas // 0' <<<"$dep")"
  observed="$(jq -r '.status.replicas // 0' <<<"$dep")"
  ready="$(jq -r '.status.readyReplicas // 0' <<<"$dep")"
  echo "$wanted $observed $ready"
}

# --- boucle sur les ScaledObjects -----------------------------------------------------
so_names="$(jq -r '.items[].metadata.name' <<<"$so_json" | sort)"
targets=()
targets_total=()
for name in $so_names; do
  so="$(jq -c --arg n "$name" '.items[] | select(.metadata.name == $n)' <<<"$so_json")"
  target="$(jq -r '.spec.scaleTargetRef.name // ""' <<<"$so")"
  ready="$(jq -r '[.status.conditions[]? | select(.type == "Ready") | .status] | first // "Unknown"' <<<"$so")"
  active="$(jq -r '[.status.conditions[]? | select(.type == "Active") | .status] | first // "Unknown"' <<<"$so")"
  active_transition="$(jq -r '[.status.conditions[]? | select(.type == "Active") | (.lastTransitionTime // "")] | first // ""' <<<"$so")"
  min_replicas="$(jq -r '.spec.minReplicaCount // 0' <<<"$so")"
  cooldown="$(jq -r '.spec.cooldownPeriod // 0' <<<"$so")"
  cron_start="$(jq -r '[.spec.triggers[]? | select(.type == "cron") | .metadata.start] | first // ""' <<<"$so")"
  cron_end="$(jq -r '[.spec.triggers[]? | select(.type == "cron") | .metadata.end] | first // ""' <<<"$so")"
  cron_tz="$(jq -r '[.spec.triggers[]? | select(.type == "cron") | .metadata.timezone] | first // ""' <<<"$so")"

  # 1. le ScaledObject est pret
  if [[ "$ready" == "True" ]]; then
    check "keda-so-ready-$name" PASS "Ready=True"
  else
    check "keda-so-ready-$name" FAIL "Ready=${ready}"
  fi

  # 2. le contrat scale-to-zero
  if ((min_replicas == 0)) && ((cooldown >= 300)); then
    check "keda-so-contract-$name" PASS "minReplicaCount=0 cooldownPeriod=${cooldown}s"
  else
    check "keda-so-contract-$name" FAIL \
      "minReplicaCount=${min_replicas} cooldownPeriod=${cooldown}s (attendu min 0 et cooldown >= 300 s)"
  fi

  # 3. la fenetre de sauvegarde (declencheur cron), lue dans le ScaledObject
  in_window=unknown
  if [[ -n "$cron_start" ]]; then
    if [[ "$cron_tz" != "Etc/UTC" && "$cron_tz" != "UTC" ]]; then
      check "keda-window-$name" FAIL "fuseau ${cron_tz:-inconnu} : la preuve ne lit que l'UTC"
    elif [[ ! "$cron_start" =~ ^[0-9]{1,2}\ [0-9]{1,2}\ \*\ \*\ \*$ ]] ||
      [[ ! "$cron_end" =~ ^[0-9]{1,2}\ [0-9]{1,2}\ \*\ \*\ \*$ ]]; then
      check "keda-window-$name" FAIL "fenetre '${cron_start} ${cron_end}' illisible (attendu 'M H * * *')"
    else
      read -r start_min start_hour _ <<<"$cron_start"
      read -r end_min end_hour _ <<<"$cron_end"
      start_hm=$((10#$start_min + 10#$start_hour * 60))
      end_hm=$((10#$end_min + 10#$end_hour * 60))
      if ((start_hm <= end_hm)); then
        if ((now_hm >= start_hm && now_hm <= end_hm)); then in_window=true; else in_window=false; fi
      else
        if ((now_hm >= start_hm || now_hm <= end_hm)); then in_window=true; else in_window=false; fi
      fi
      if [[ "$in_window" == "true" ]]; then
        state="ouverte"
      else
        state="fermee"
      fi
      check "keda-window-$name" PASS \
        "${start_min} ${start_hour} -> ${end_min} ${end_hour} UTC : $state (maintenant $now_label)"
    fi
  fi

  # 4. l'etat observe du workload cible
  if [[ -z "$target" ]]; then
    check "keda-zero-$name" BLOCKED "ScaledObject sans scaleTargetRef"
    continue
  fi
  if ! replicas_line="$(target_replicas "$target")"; then
    check "keda-zero-$name" BLOCKED "lecture du Deployment $target impossible : ${replicas_line#ERR }"
    continue
  fi
  wanted="${replicas_line%% *}"
  observed="${replicas_line#* }"
  observed="${observed%% *}"
  ready="${replicas_line##* }"
  targets+=("$target")
  targets_total+=("$observed")

  expected=unknown
  why="Active=${active}"
  cooldown_left=0 # secondes restantes de cooldown ; 0 si la fenetre est ecoulee
  if [[ "$active" == "True" ]]; then
    expected=up
    why="trafic en cours (Active=True)"
  elif [[ "$active" == "False" ]]; then
    expected=down
    why="aucun trafic (Active=False)"
    # Le cooldownPeriod est le delai que KEDA attend, apres le dernier declenchement
    # actif, avant de ramener la charge a zero : pendant cette fenetre `Active` est deja
    # False alors que le Deployment garde legitimement son replica. L'etat observe se
    # compare donc au cooldown (transition Active lue dans le ScaledObject), pas a
    # `Active` seul : sinon un cluster sain serait declare en echec.
    if ((cooldown > 0)) && [[ -n "$active_transition" && -n "$now_epoch" ]]; then
      transition_epoch="$(to_epoch "$active_transition")"
      if [[ -n "$transition_epoch" ]]; then
        elapsed=$((now_epoch - transition_epoch))
        if ((elapsed < 0)); then elapsed=0; fi
        if ((elapsed < cooldown)); then
          cooldown_left=$((cooldown - elapsed))
          why="aucun trafic (Active=False) mais cooldownPeriod=${cooldown}s en cours (${elapsed}s ecoules)"
        fi
      fi
    fi
  fi
  # La fenetre de sauvegarde ouverte l'emporte : Active=False dit que le trafic s'est arrete,
  # pas que la fenetre est fermee ; sans pod, ni Velero ni Longhorn ne copient le volume
  # (PLT-601, PLT-187).
  if [[ "$in_window" == "true" ]]; then
    expected=up
    if [[ "$active" == "True" ]]; then
      why="trafic en cours (Active=True) et fenetre de sauvegarde ouverte"
    else
      why="fenetre de sauvegarde ouverte"
    fi
  fi

  if [[ "$expected" == "unknown" ]]; then
    check "keda-zero-$name" BLOCKED "$why : etat attendu indetermine (le workload ne peut etre ni juge leve ni juge a zero)"
  elif [[ "$expected" == "up" ]]; then
    if ((ready >= 1)); then
      check "keda-zero-$name" PASS "$ready replica(s) prete(s) sur $observed (voulu $wanted) - $why"
    elif ((observed >= 1)); then
      check "keda-zero-$name" FAIL "$observed replica(s) mais 0 prete : le workload ne tient pas le poste - $why"
    else
      check "keda-zero-$name" FAIL "0 replica alors que $why : le workload ne tient pas le poste"
    fi
  else
    if ((observed == 0)); then
      check "keda-zero-$name" PASS "0 replica (voulu $wanted) - $why"
    elif ((cooldown_left > 0)); then
      # Le cooldown n'est pas ecoule : KEDA attend encore avant de ramener a zero, le
      # replica observe est legitime (y compris un pod en cours de terminaison, encore
      # compte par status.replicas). Ce n'est pas un retard, ce n'est pas un echec.
      check "keda-zero-$name" PASS \
        "$observed replica(s) encore levee(s), $ready prete(s) - $why (remise a zero dans ${cooldown_left}s)"
    else
      check "keda-zero-$name" FAIL "$observed replica(s) alors que $why : le workload dort trop tard"
    fi
  fi
done

# --- le reveil sur la premiere requete ------------------------------------------------
if ((${#wake_urls[@]} == 0)); then
  # Sans URL, le reveil sur la premiere requete n'est pas observe : le verdict global ne
  # peut pas etre PASS (un controle non lance n'est jamais un PASS).
  check keda-wake BLOCKED "--wake-url absent : le reveil sur la premiere requete n'est pas prouve"
else
  asleep=()
  for i in "${!targets[@]}"; do
    if ((${targets_total[$i]} == 0)); then asleep+=("$i"); fi
  done
  if ((${#asleep[@]} == 0)); then
    check keda-wake BLOCKED "aucun workload ne dormait : le reveil n'est pas prouve"
  else
    # Les requetes partent en parallele : chacune vise un chemin, donc un InterceptorRoute
    # et un workload. Le proxy KEDA tient la requete jusqu'a ce que la cible soit prete,
    # donc la reponse peut expirer alors que le reveil, lui, a bien eu lieu.
    deadline=$(( $(date +%s) + wake_timeout ))
    for i in "${!wake_urls[@]}"; do
      (
        rc=0
        code="$(curl --silent --show-error --output /dev/null --max-time "$wake_timeout" \
          --write-out '%{http_code}' "${wake_urls[$i]}" 2>/dev/null)" || rc=$?
        [[ "$code" =~ ^[0-9]{3}$ ]] || code=000
        printf '%s %s\n' "$rc" "$code" >"$work/curl-$i"
      ) &
    done

    # Le reveil se juge sur l'etat observe des workloads : chacun de ceux qui dormaient
    # doit etre pret. Un seul reveille sur deux ne prouve pas le contrat des deux.
    woke=""
    missing=""
    wake_error=""
    while :; do
      woke=""
      missing=""
      wake_error=""
      for i in "${asleep[@]}"; do
        if ! line="$(target_replicas "${targets[$i]}")"; then
          # Une lecture en echec n'est pas une preuve d'absence de reveil : c'est un acces
          # refuse, donc un BLOCKED et non un FAIL.
          wake_error="${line#ERR }"
          break
        fi
        ready_now="${line##* }"
        if [[ "$ready_now" =~ ^[0-9]+$ ]] && ((ready_now >= 1)); then
          woke="$woke ${targets[$i]}"
        else
          missing="$missing ${targets[$i]}"
        fi
      done
      if [[ -n "$wake_error" ]]; then break; fi
      if [[ -z "$missing" ]]; then break; fi
      if (( $(date +%s) >= deadline )); then break; fi
      sleep "${KEDA_PROOF_WAKE_RETRY_DELAY_SECONDS:-5}"
    done
    wait || true
    woke="${woke# }"

    # Les reponses HTTP : une preuve accessoire. Un curl expire (rc 28) ne dit rien du
    # reveil, l'etat observe fait foi ; une requete qui n'a pas atteint l'app (rc de
    # connexion) ne prouve aucun reveil.
    http_summary=""
    request_failed=""
    expired=""
    for i in "${!wake_urls[@]}"; do
      rc=1
      code=000
      if [[ -f "$work/curl-$i" ]]; then
        read -r rc code <"$work/curl-$i" || true
      fi
      [[ "$code" =~ ^[0-9]{3}$ ]] || code=000
      http_summary="${http_summary:+${http_summary}, }$(url_label "${wake_urls[$i]}")=$code"
      if [[ "$rc" != 0 && "$rc" != 28 ]]; then
        request_failed="curl($rc) sur $(url_label "${wake_urls[$i]}") : la requete n'a pas abouti"
      elif [[ "$rc" == 28 ]]; then
        expired="${expired:+${expired}, }curl expire sur $(url_label "${wake_urls[$i]}") (rc=28)"
      elif [[ ! "$code" =~ ^(200|204|301|302|401|403)$ ]]; then
        request_failed="http=$code sur $(url_label "${wake_urls[$i]}") : la requete n'a pas abouti"
      fi
    done

    if [[ -n "$wake_error" ]]; then
      check keda-wake BLOCKED "lecture du Deployment impossible pendant le reveil : $wake_error"
    elif [[ -n "$request_failed" ]]; then
      check keda-wake FAIL "$request_failed"
    elif [[ -n "$missing" ]]; then
      check keda-wake FAIL \
        "reveil incomplet :$missing toujours a zero ; une URL par chemin (InterceptorRoute) est necessaire pour les couvrir${expired:+ ; $expired}"
    else
      check keda-wake PASS "reveil :$woke ; http=$http_summary${expired:+ ; $expired}"
    fi
  fi
fi

if ((failures > 0)); then
  echo "KEDA_SCALE_TO_ZERO_PROOF=FAIL"
  exit 1
elif ((blocked > 0)); then
  echo "KEDA_SCALE_TO_ZERO_PROOF=BLOCKED"
  exit 2
fi
echo "KEDA_SCALE_TO_ZERO_PROOF=PASS"
