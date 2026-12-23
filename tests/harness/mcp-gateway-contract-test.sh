#!/usr/bin/env bash
# PLT-769 : contrat de la passerelle MCP des agents.
#
#   bash tests/harness/mcp-gateway-contract-test.sh
#
# Refuse : une route sans authentification stricte ; une liste d'outils ou une garde differente
# de celles ecrites ici ; une sortie reseau heritee ; une audience partagee entre profils ;
# un profil sans client Authentik lie au seul groupe de son proprietaire ; une route
# publique ; une image sans digest ; un secret litteral.
# Statique : aucun reseau, aucune ecriture, aucun port. Seule exception, en fin de fichier : avec
# AGENTGATEWAY_BIN, un essai local de la passerelle (ports 127.0.0.1, fichiers temporaires).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
python3 - <<'PY'
import re, sys, yaml

class Loader(yaml.SafeLoader):
    pass
Loader.add_multi_constructor("!", lambda l, s, n: (
    l.construct_sequence(n) if isinstance(n, yaml.SequenceNode) else l.construct_scalar(n)))

app = "k8s/applications/platform/mcp-gateway"
config = yaml.safe_load(open(f"{app}/config.yaml"))
blueprint = yaml.load(open("k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml"), Loader)
errors = []
# Exact allowlists: widening a right must change this file too, in the same review.
READ = {"ha": {"homeassistant__GetLiveContext", "llm__GetDateTime", "todo__get_items", "media_player__search_media"}}
WRITE = {"ha": {"intent__HassTurnOn", "intent__HassTurnOff", "light__HassLightSet",
                "todo__HassListAddItem", "todo__HassListCompleteItem",
                "media_player__HassMediaPause", "media_player__HassMediaUnpause",
                "media_player__HassMediaNext", "media_player__HassMediaPrevious",
                "media_player__HassSetVolume", "media_player__HassSetVolumeRelative",
                "media_player__HassMediaPlayerMute", "media_player__HassMediaPlayerUnmute",
                "vacuum__HassVacuumStart", "vacuum__HassVacuumReturnToBase", "vacuum__HassVacuumCleanArea",
                "script__maison_musique_jouer", "script__maison_musique_pause",
                "script__maison_musique_reprendre", "script__maison_musique_transferer",
                "script__maison_musique_volume"}}
# SparkyFitness: guarded tool -> (admitted actions, refused actions).
SF = {
    "manage_exercise": ("search_exercises list_exercise_diary get_workout_presets get_workout_preset get_exercise_details get_exercise_progress suggest_alternatives get_workout_coaching create_exercise duplicate_exercise log_exercise log_workout_preset log_workout update_exercise_entry create_workout_preset update_workout_preset rate_workout", "delete_exercise_entry delete_workout_preset"),
    "manage_food": ("search_food lookup_food_nutrition list_meal_types search_meal list_diary get_nutritional_summary get_water_history log_food log_external_food create_food log_meal update_entry set_food_notes set_food_barcode update_food update_food_variant copy_from_yesterday save_as_meal_template log_water", "delete_entry delete_food"),
    "manage_workout_plans": ("list_workout_plans get_workout_plan get_active_workout_plan propose_plan_changes apply_plan_changes create_workout_plan update_workout_plan", "delete_workout_plan"),
    "manage_run_program": ("get_run_program get_fitness_tests set_run_program_enabled repeat_run_program_week move_run_program set_run_program_schedule adjust_run_program_running", "start_run_program realign_run_program"),
    "manage_checkin": ("list_categories list_checkin_diary get_fasting_status get_biometrics_history get_custom_metrics_history get_oral_care_summary log_biometrics log_custom_metric create_category log_mood log_fasting log_sleep", ""),
    "manage_symptoms": ("list_definitions list_entries get_ongoing list_options get_metrics create_definition update_definition log_entry start_episode update_severity end_episode mark_symptom_free create_option", "delete_definition"),
    "manage_medications": ("list_medications get_medication list_entries list_injections list_schedules log log_injection update_entry", "delete_entry delete_medication delete_schedule create_medication update_medication add_schedule"),
    "manage_custom_nutrients": ("list_custom_nutrients get_custom_nutrient create_custom_nutrient update_custom_nutrient", "delete_custom_nutrient"),
    "manage_water_containers": ("list_water_containers get_water_container create_water_container update_water_container set_primary_water_container", "delete_water_container"),
    "manage_favorites": ("list_favorites add_favorite", "remove_favorite"),
    "manage_allergens": ("list_allergens add_allergen", "remove_allergen"),
    "manage_meal_plans": ("list_meal_plans get_meal_plan duplicate_meal_plan", "delete_meal_plan"),
    "manage_progress_photos": ("list_photo_dates list_photos", "delete_photo"),
    "get_sleep_science": ("sleep_debt mctq_stats daily_need energy_curve chronotype data_sufficiency recalculate_baseline", ""),
    "manage_habits": ("list_habits log_habit get_habit_history", ""),
    "manage_goals": ("get_goals list_goal_timeline", "set_goals"),
    "manage_profile": ("get_profile get_preferences", "update_profile update_preferences"),
    "food_assistant_state": ("list_preferences list_tasks get_task", "remember_preference forget_preference start_task checkpoint_task cancel_task resume_task"),
}
SF_READ = ("list_exercises get_exercise_details search_exercises get_exercise_diary get_daily_exercise_totals get_recent_exercise_entries get_exercise_usage get_exercise_progress get_exercise_stats "
           "list_foods get_food_details search_foods get_food_diary get_nutrition_summary get_day_status get_recent_food_entries get_food_usage get_caffeine_kinetics get_blood_alcohol get_barcode "
           "get_goal_snapshot get_health_summary analyze_trends get_30_day_trends detect_patterns generate_coaching_plan review_calorie_target check_engagement get_logging_streak get_contextual_nudge get_integrations get_synced_data get_report get_daily_report get_dashboard compare_metrics daily_checkin_wizard")
READ["sf"] = {"sparky_" + t for t in SF_READ.split()}
WRITE["sf"] = {"sparky_" + t for t in SF}
READ["pl"] = set(("list_documents query_documents search_documents get_document get_document_content "
                  "list_document_notes list_tags list_correspondents get_correspondent list_document_types "
                  "get_document_type list_custom_fields get_custom_field list_storage_paths list_tasks").split())
PL_RULES = "create_tag update_tag create_correspondent update_correspondent create_document_type update_document_type"
WRITE["pl"] = set(("create_document_note create_custom_field update_document " + PL_RULES).split())

# Calls that must stay refused. An action is refused because it is missing from the admitted list
# of its tool; an argument is refused by the guard built from these tables.
SF_REFUSED_ACTIONS = {
    "manage_run_program": ["start_run_program", "realign_run_program"],
    "manage_workout_plans": ["delete_workout_plan"],
    "manage_exercise": ["delete_exercise_entry", "delete_workout_preset"],
    "manage_food": ["delete_entry", "delete_food"],
}
SF_REPLACING = [("manage_workout_plans", "update_workout_plan", ["sessions", "assignments", "schedule_type"]),
                ("manage_exercise", "update_workout_preset", ["exercises"])]
SF_NO_EMPTY_NOTES = ["set_food_notes", "update_entry"]
for tool, actions in SF_REFUSED_ACTIONS.items():
    for action in actions:
        if action in SF[tool][0].split() or action not in SF[tool][1].split():
            errors.append(f"sparky_{tool}: {action} doit etre refusee")
for tool, (ok, ko) in SF.items():
    for action in ok.split():
        if action.startswith(("delete_", "remove_", "forget_", "cancel_")) or action in ko.split():
            errors.append(f"sparky_{tool}: action destructive admise ({action})")

def replacing(tool, action, args):
    has = " || ".join(f"has(mcp.params.arguments.{a})" for a in args)
    return (f'(mcp.params.name.endsWith("sparky_{tool}") && mcp.params.arguments.action == "{action}" && '
            + (f"({has}))" if len(args) > 1 else f"{has})"))

def cel_list(words):
    return "[" + ", ".join(f'"{w}"' for w in words.split()) + "]"

PLAIN = r'''r"^[^\[\]{}(),:/\\]{1,200}$"'''
GUARDRAILS = [" ".join(g.split()) for g in (
    """(mcp.params.name.endsWith("intent__HassTurnOn") ||
      mcp.params.name.endsWith("intent__HassTurnOff")) &&
      !(has(mcp.params.arguments) && has(mcp.params.arguments.domain) &&
      size(mcp.params.arguments.domain) > 0 &&
      mcp.params.arguments.domain.all(d, d in ["light", "fan", "media_player"]))""",
    """mcp.params.name.endsWith("script__maison_musique_jouer") &&
      !(has(mcp.params.arguments) && has(mcp.params.arguments.recherche) &&
      mcp.params.arguments.recherche.matches(PLAIN))""",
    """mcp.params.name.endsWith("media_player__search_media") &&
      has(mcp.params.arguments) && (has(mcp.params.arguments.within_media_content_id) ||
      (has(mcp.params.arguments.search_query) &&
      !mcp.params.arguments.search_query.matches(PLAIN)))""",
    """mcp.params.name.contains("script__maison_musique_") &&
      !(has(mcp.params.arguments) && has(mcp.params.arguments.enceinte) &&
      mcp.params.arguments.enceinte.matches("^media_player[.][a-z0-9_]+$") &&
      (!has(mcp.params.arguments.source) || mcp.params.arguments.source == "" ||
      mcp.params.arguments.source.matches("^media_player[.][a-z0-9_]+$")))""",
    'mcp.params.name.contains("sparky_") && [ '
    + ", ".join(f'["sparky_{t}", {cel_list(ok)}, {cel_list(ko)}]' for t, (ok, ko) in SF.items())
    + """ ].exists(g, mcp.params.name.endsWith(g[0]) &&
      (!(has(mcp.params.arguments) && has(mcp.params.arguments.action) &&
      mcp.params.arguments.action in g[1]) ||
      mcp.params.arguments.exists(k, k in g[1] || k in g[2])))""",
    """(mcp.params.name.endsWith("sparky_manage_exercise") &&
      has(mcp.params.arguments) && has(mcp.params.arguments.is_public)) ||
      (mcp.params.name.endsWith("sparky_manage_food") &&
      has(mcp.params.arguments) && has(mcp.params.arguments.update_existing_entries))""",
    " || ".join(replacing(*case) for case in SF_REPLACING),
    'mcp.params.name.contains("sparky_") && has(mcp.params.arguments) && '
    'has(mcp.params.arguments.notes) && has(mcp.params.arguments.action) && '
    f'mcp.params.arguments.action in {cel_list(" ".join(SF_NO_EMPTY_NOTES))} && '
    r'''!mcp.params.arguments.notes.matches(r"\S")''',
    r"""mcp.params.name.endsWith("update_document") && has(mcp.params.arguments) &&
      (has(mcp.params.arguments.owner) || has(mcp.params.arguments.content) ||
      has(mcp.params.arguments.custom_fields) ||
      (has(mcp.params.arguments.title) &&
      !mcp.params.arguments.title.matches(r"\S")))""",
    f"""{cel_list(PL_RULES)}.exists(t,
      mcp.params.name.endsWith(t)) && has(mcp.params.arguments) &&
      (has(mcp.params.arguments.match) ||
      has(mcp.params.arguments.matching_algorithm))""")]
GUARDRAILS = [g.replace("PLAIN", PLAIN) for g in GUARDRAILS]
# PLT-781: `.` and `-` admitted in a name because RHDH tools are `<plugin>.<action>` with hyphens; the lists stay exact.
RULE = re.compile(r'^mcp\.tool\.target == "([a-z]+)" && mcp\.tool\.name in \[\s*((?:"[A-Za-z0-9_.-]+",?\s*)+)\]$')
RHDH_TOOLS = {"software-catalog-mcp-extras.query-catalog-entities", "techdocs-mcp-extras.fetch-techdocs",
              "techdocs-mcp-extras.retrieve-techdocs-content", "techdocs-mcp-extras.analyze-techdocs-coverage", "search.query"}
RHDH_TARGET = ("http://rhdh-poc-developer-hub.rhdh-poc.svc.cluster.local:7007/api/mcp-actions/v1", {"file": "/secrets/rhdh/token"})
REDIRECTS = {
    "mcp-paul-agent": [
        {"matching_mode": "strict", "url": "http://127.0.0.1:8459/callback"},
        {"matching_mode": "strict", "url": "https://ai.smadja.dev/mcp/oauth/callback"},
    ],
    "mcp-paul-claude-code": [
        {"matching_mode": "strict", "url": "http://localhost:8456/callback"},
    ],
    "mcp-paul-hermes": [
        {"matching_mode": "strict", "url": "http://127.0.0.1:8457/callback"},
        {"matching_mode": "strict", "url": "https://hermes-t-6e91c2a8.smadja.dev/api/mcp/oauth/callback/home_assistant"},
    ],
    "mcp-engineering": [
        {"matching_mode": "strict", "url": "http://127.0.0.1:8458/callback"},
        {"matching_mode": "strict", "url": "https://hermes-engineering.smadja.dev/api/mcp/oauth/callback/engineering"},
    ],
}

if set(config) != {"config", "frontendPolicies", "binds"}:
    errors.append("section de configuration non controlee")
logged = config["frontendPolicies"]["accessLog"]["add"]
if not {"write_tool", "write_ticket", "write_fields"} <= set(logged):
    errors.append("journal des ecritures Linear (outil, ticket, champs) absent")
routes = [r for b in config["binds"] for l in b["listeners"] for r in l["routes"]]
# Routes without an Authentik client (static key, checked below): `optio` (PLT-961) and `claude-cloud`
# (Cloudflare MCP portal). Route -> the only key identity admitted on it.
STATIC_KEY_ROUTES = {"optio": "optio-agents", "claude-cloud": "claude-cloud-portal"}
EMPTY_LISTINGS = {"conditional": [{
    "condition": 'json(request.body).method in ["prompts/list", "resources/list", "resources/templates/list"]',
    "response": {"body": (
        r'string(response.body).contains("\"error\":{\"code\":-32601,") '
        r'? "event: message\ndata: " + toJson({"jsonrpc": "2.0", "id": json(request.body).id, '
        r'"result": {{"prompts/list": "prompts", "resources/list": "resources", '
        r'"resources/templates/list": "resourceTemplates"}[json(request.body).method]: []}}) + "\n\n" '
        r': string(response.body)')}}]}
# PLT-796 : une identite est appliquee avant sa route (la passerelle lit son JWKS au chargement).
IDENTITIES_FIRST = []
oauth_names = list(dict.fromkeys([r["name"] for r in routes if r["name"] not in STATIC_KEY_ROUTES] + IDENTITIES_FIRST))
if {f"mcp-{n}" for n in oauth_names} != set(REDIRECTS):
    errors.append("profils MCP differents des clients OAuth declares")
def occurrences(node, key):
    if isinstance(node, dict):
        return (key in node) + sum(occurrences(v, key) for v in node.values())
    return sum(occurrences(v, key) for v in node) if isinstance(node, list) else 0
# Ailleurs que dans les policies d'une route (backends[], targets[], listener...), la boucle ci-dessous ne la verrait pas.
if occurrences(config, "transformations") != sum("transformations" in r["policies"] for r in routes):
    errors.append("transformations admise dans les seules policies de route, jamais dans un backend ou un target")
audiences = []
if "paul-agent" not in [r["name"] for r in routes]:
    errors.append("paul-agent: route de l'agent personnel absente")
# PLT-796 : liste propre a cet agent. Un outil ajoute aux autres profils ne s'ouvre pas ici sans revue.
PAUL_AGENT_HA = set((
    "homeassistant__GetLiveContext llm__GetDateTime todo__get_items media_player__search_media "
    "intent__HassTurnOn intent__HassTurnOff light__HassLightSet todo__HassListAddItem todo__HassListCompleteItem "
    "media_player__HassMediaPause media_player__HassMediaUnpause media_player__HassMediaNext "
    "media_player__HassMediaPrevious media_player__HassSetVolume media_player__HassSetVolumeRelative "
    "media_player__HassMediaPlayerMute media_player__HassMediaPlayerUnmute vacuum__HassVacuumStart "
    "vacuum__HassVacuumReturnToBase vacuum__HassVacuumCleanArea script__maison_musique_jouer "
    "script__maison_musique_pause script__maison_musique_reprendre script__maison_musique_transferer "
    "script__maison_musique_volume").split())
# D-2026-12-22-09 : lecture de l'agenda, ouverte a cet agent seulement (aucun autre profil ne l'a).
PAUL_AGENT_HA.add("calendar__get_events")
# D-2026-12-22-09 (PLT-1056) : tickets Linear par la passerelle, lecture et creation seulement.
PAUL_AGENT_LINEAR = set(("list_issues get_issue list_projects get_project list_comments "
                         "list_milestones get_milestone").split())
PAUL_AGENT_TARGETS = {"ha": ("http://10.0.20.60:8123/api/mcp/assist", None),
                      "linear": ("https://mcp.linear.app/mcp/readonly", "/secrets/engineering-linear/api-key"),
                      "linearwrite": ("https://mcp.linear.app/mcp", "/secrets/engineering-linear-write/api-key")}
for route in routes:
    name, pol = route["name"], route["policies"]
    auth = pol.get("mcpAuthentication") or {}
    if name in STATIC_KEY_ROUTES:
        # Cle statique : seul le SHA-256 est dans Git, jamais la cle ; pas de melange avec OAuth.
        api_key = pol.get("apiKey") or {}
        keys = api_key.get("keys") or []
        if api_key.get("mode") != "strict" or auth or len(keys) != 1 \
                or set(keys[0]) != {"keyHash", "metadata"} \
                or not re.fullmatch(r"sha256:[0-9a-f]{64}", str(keys[0].get("keyHash"))) \
                or keys[0]["metadata"].get("name") != STATIC_KEY_ROUTES[name]:
            errors.append(f"{name}: cle statique stricte (keyHash sha256 seul, identite {STATIC_KEY_ROUTES[name]}) exigee")
        if [m.get("path") for m in route["matches"]] != [{"exact": f"/{name}/mcp"}]:
            errors.append(f"{name}: un seul chemin /{name}/mcp, sans decouverte OAuth")
    else:
        if auth.get("mode") != "strict":
            errors.append(f"{name}: authentification stricte absente")
        aud = auth.get("audiences") or []
        if aud != [f"mcp-{name}"] or auth.get("clientId") != f"mcp-{name}" \
                or auth.get("issuer") != f"https://auth.smadja.dev/application/o/mcp-{name}/":
            errors.append(f"{name}: audience, client ou issuer ne designent pas le profil")
        audiences += aud
    claims = (auth.get("jwtValidationOptions") or {}).get("requiredClaims") or []
    if name == "engineering" and not {"exp", "sub", "aud", "iss"} <= set(claims):
        errors.append("engineering: claims exp, sub, aud et iss exiges sur chaque appel")
    if name == "engineering" and (auth.get("resourceMetadata") or {}).get("bearerMethodsSupported") != ["header"]:
        errors.append("engineering: jeton porteur en en-tete seulement")
    rules =(pol.get("mcpAuthorization") or {}).get("rules") or []
    allowed = {}
    for rule in rules:
        match = RULE.match(" ".join(rule.get("allow", "").split()))
        if set(rule) != {"allow"} or not match:
            errors.append(f"{name}: seule la forme allow cible && liste d'outils est admise")
            continue
        allowed.setdefault(match[1], set()).update(re.findall(r'"([A-Za-z0-9_.-]+)"', match[2]))
    expected_tools = ({"linear": {"list_issues", "get_issue", "list_projects", "get_project",
                                  "list_comments", "list_milestones", "get_milestone"},
                       "linearwrite": {"save_issue", "save_comment"},
                       "argo": {"list_applications", "get_application"},
                       "github": {"get_file_contents", "list_branches", "list_commits", "list_pull_requests", "pull_request_read", "list_issues", "issue_read", "search_repositories"},
                       "optio": {"optio_list_work", "optio_get_work", "optio_list_runs"},
                       "rhdh": RHDH_TOOLS}
                      if name == "engineering" else
                      {"linear": {"list_issues", "get_issue", "list_projects", "get_project",
                                  "list_comments", "list_milestones", "get_milestone"},
                       "github": {"get_file_contents", "list_branches", "list_commits", "list_pull_requests", "pull_request_read", "list_issues", "issue_read", "search_repositories", "search_code"},
                       "rhdh": RHDH_TOOLS}
                      if name == "optio" else
                      {"argo": {"list_applications", "get_application"},
                       "optio": {"optio_list_work", "optio_get_work", "optio_list_runs"},
                       "rhdh": RHDH_TOOLS}
                      if name == "claude-cloud" else
                      {"ha": PAUL_AGENT_HA, "linear": PAUL_AGENT_LINEAR, "linearwrite": {"save_issue"}}
                      if name == "paul-agent" else {t: READ[t] | WRITE[t] for t in READ})
    if allowed != expected_tools:
        errors.append(f"{name}: liste d'outils differente de la liste revue")
    # Seule reecriture admise : les listes prompts/resources que les amonts n'ont pas (portail MCP Cloudflare).
    if pol.get("transformations") != (EMPTY_LISTINGS if name == "claude-cloud" else None):
        errors.append(f"{name}: transformation de reponse absente ou differente de la reecriture revue")
    processors = (pol.get("mcpGuardrails") or {}).get("processors") or []
    engineering_guards = [
        "mcp.params.name.endsWith(\"save_issue\") && !(has(mcp.params.arguments) && ((has(mcp.params.arguments.team) && mcp.params.arguments.team in [\"Platform\", \"Products\", \"PLT\", \"PRD\"] && has(mcp.params.arguments.title) && has(mcp.params.arguments.description) && mcp.params.arguments.all(k, k in [\"team\", \"title\", \"description\", \"priority\"])) || (has(mcp.params.arguments.id) && mcp.params.arguments.id.matches(r\"^(PLT|PRD)-[0-9]+$\") && mcp.params.arguments.all(k, k in [\"id\", \"state\", \"priority\", \"milestone\", \"project\", \"dueDate\", \"addLabels\", \"removeLabels\", \"blocks\", \"blockedBy\", \"removeBlocks\", \"removeBlockedBy\", \"patch\"]))))",
        "mcp.params.name.endsWith(\"save_issue\") && has(mcp.params.arguments) && has(mcp.params.arguments.removeLabels) && (type(mcp.params.arguments.removeLabels) != list || !mcp.params.arguments.removeLabels.all(l, l.matches(r\"(?i)^(wip:optio|exec:(local|cloud)|agent:(opus|sonnet|haiku|claude|codex)|différé|intake|needs-operator)$\")))",
        "mcp.params.name.endsWith(\"save_issue\") && has(mcp.params.arguments) && has(mcp.params.arguments.patch) && !mcp.params.arguments.patch.all(p, p.op == \"append\")",
        "mcp.params.name.endsWith(\"save_comment\") && !(has(mcp.params.arguments) && has(mcp.params.arguments.issueId) && has(mcp.params.arguments.body) && mcp.params.arguments.all(k, k in [\"issueId\", \"body\"]) && size(mcp.params.arguments.body) > 0 && size(mcp.params.arguments.body) <= 4000)",
        "mcp.params.name.endsWith(\"save_comment\") && has(mcp.params.arguments) && has(mcp.params.arguments.body) && mcp.params.arguments.body.matches(r\"(?i)(optio-|reste\\s*:\\s*preuve|[\\\\&<\\[])\")",
        "mcp.params.name.endsWith(\"list_applications\") && !(has(mcp.params.arguments) && has(mcp.params.arguments.limit) && int(mcp.params.arguments.limit) >= 1 && int(mcp.params.arguments.limit) <= 10)",
        "mcp.params.name.endsWith(\"list_comments\") && !(has(mcp.params.arguments) && has(mcp.params.arguments.limit) && int(mcp.params.arguments.limit) >= 1 && int(mcp.params.arguments.limit) <= 10)",
    ]
    PAUL_CREATE_GUARD = (
        "mcp.params.name.endsWith(\"save_issue\") && !(has(mcp.params.arguments) && "
        "mcp.params.arguments.all(k, k in [\"team\", \"title\", \"description\", \"priority\", \"labels\"]) && "
        "has(mcp.params.arguments.team) && mcp.params.arguments.team in [\"Platform\", \"Products\", \"PLT\", \"PRD\"] && "
        "has(mcp.params.arguments.title) && has(mcp.params.arguments.description) && "
        "has(mcp.params.arguments.labels) && type(mcp.params.arguments.labels) == list && "
        "size(mcp.params.arguments.labels) == 2 && \"Needs-operator\" in mcp.params.arguments.labels && "
        "\"Attend:décision\" in mcp.params.arguments.labels)")
    expected_guards = (engineering_guards if name == "engineering"
                       else [engineering_guards[-1]] if name == "optio"
                       else [engineering_guards[-2]] if name == "claude-cloud"
                       else GUARDRAILS + [PAUL_CREATE_GUARD, engineering_guards[-1]])
    if [" ".join(g.get("condition", "").split()) for g in processors] != expected_guards \
            or any(g.get("kind") != "expression" or g.get("methods") != {"tools/call": "request"} or not g.get("reject")
                   for g in processors):
        errors.append(f"{name}: garde sur les arguments absente ou modifiee")
    if name == "paul-agent":
        # Miroir Python de la garde de creation figee ci-dessus, et refus des outils Linear non listes.
        def create_rejects(args):
            labels = args.get("labels")
            return not (all(k in ["team", "title", "description", "priority", "labels"] for k in args)
                        and args.get("team") in ["Platform", "Products", "PLT", "PRD"]
                        and "title" in args and "description" in args and isinstance(labels, list)
                        and len(labels) == 2 and "Needs-operator" in labels and "Attend:décision" in labels)
        held = {"team": "Platform", "title": "t", "description": "d", "labels": ["Needs-operator", "Attend:décision"]}
        refused = [{}, {k: v for k, v in held.items() if k != "labels"}, {**held, "labels": []},
                   {**held, "labels": ["Needs-operator"]}, {**held, "labels": ["Needs-operator", "Needs-operator"]},
                   {**held, "labels": ["Needs-operator", "Attend:décision", "wip:optio"]},
                   {**held, "state": "Todo"}, {**held, "id": "PLT-1"}, {**held, "addLabels": ["wip:optio"]},
                   {**held, "removeLabels": ["Needs-operator"]}, {**held, "assignee": "me"},
                   {**held, "team": "Other"}, {"id": "PLT-1", "state": "Done"}]
        if create_rejects(held) or create_rejects({**held, "team": "PRD", "priority": 2}) \
                or not all(create_rejects(x) for x in refused):
            errors.append("paul-agent: garde de creation de ticket differente de la politique attendue")
        unlisted = [("linearwrite", t) for t in ["save_comment", "delete_comment", "delete_issue", "create_issue_label",
                                                 "save_project", "save_document"]] \
            + [("linear", t) for t in ["list_users", "get_user", "list_documents", "save_issue"]]
        if any(tool in allowed.get(target, set()) for target, tool in unlisted):
            errors.append("paul-agent: un outil Linear non liste est admis")
    if name == "engineering":
        # Miroir Python des deux conditions CEL figees ci-dessus (meme forme : « rejette si ... »). Le test
        # statique n'evalue pas le CEL ; la qualification runtime sur la passerelle reste le controle reel.
        conditions = " ".join(" ".join(g.get("condition", "").split()) for g in processors)
        gate = re.search(r'removeLabels\.all\(l, l\.matches\(r"(.*?)"\)\)', conditions)
        UPDATE = ["id", "state", "priority", "milestone", "project", "dueDate", "addLabels", "removeLabels",
                  "blocks", "blockedBy", "removeBlocks", "removeBlockedBy", "patch"]

        def guard_rejects(args):
            create = (args.get("team") in ["Platform", "Products", "PLT", "PRD"]
                      and "title" in args and "description" in args
                      and all(k in ["team", "title", "description", "priority"] for k in args))
            update = (isinstance(args.get("id"), str)
                      and re.search(r"^(PLT|PRD)-[0-9]+$", args["id"]) is not None
                      and all(k in UPDATE for k in args))
            labels = args.get("removeLabels", [])
            gated = gate is None or not isinstance(labels, list) or not all(re.search(gate[1], x) for x in labels)
            rewrite = any(p.get("op") != "append" for p in args.get("patch", []))
            return not (create or update) or gated or rewrite
        new = {"team": "Platform", "title": "t", "description": "d"}
        accepted = [new, {**new, "team": "PRD", "priority": 1},
                    {"id": "PLT-1", "state": "Done"}, {"id": "PRD-20", "priority": 1},
                    {"id": "PLT-1", "milestone": "M1", "project": "P", "dueDate": "2027-01-01"},
                    {"id": "PLT-1", "addLabels": ["wip:optio"]}, {"id": "PLT-1", "removeLabels": ["exec:local"]},
                    {"id": "PLT-1", "removeLabels": ["wip:optio", "Différé", "agent:opus", "Intake"]},
                    {"id": "PLT-1", "addLabels": ["Needs-operator"]},
                    {"id": "PLT-1", "removeLabels": ["Needs-operator"]},
                    {"id": "PLT-1", "blockedBy": ["PLT-2"], "removeBlocks": ["PLT-3"]},
                    {"id": "PLT-1", "patch": [{"op": "append", "text": "Depot: kube-ops"}]}]
        rejected = [{}, {"id": "OPS-1", "priority": 2}, {**new, "team": "Other"}, {"team": "Platform", "title": "t"},
                    {**new, "assignee": "me"}, {**new, "labels": ["wip:x"]}, {**new, "state": "Done"},
                    {"id": "PLT-1", "labels": []}, {"id": "PLT-1", "assignee": "me"}, {"id": "PLT-1", "delegate": "x"},
                    {"id": "PLT-1", "team": "Products"}, {"id": "PLT-1", "title": "t"},
                    {"id": "PLT-1", "description": "d"}, {"id": "PLT-1", "duplicateOf": "PLT-2"},
                    {"id": "PLT-1", "parentId": "PLT-2"}, {"id": "PLT-1", "cycle": "1"},
                    {"id": "PLT-1", "removeLabels": ["Needs-operator", "Attend:décision"]},
                    {"id": "PLT-1", "removeLabels": ["exec:local", "needs operator"]},
                    {"id": "PLT-1", "removeLabels": ["ATTEND:décision"]},
                    {"id": "PLT-1", "removeLabels": ["cc3f7eef-9d19-4dd9-9537-d9579e3d7b06"]},
                    {"id": "PLT-1", "removeLabels": ["wip:claude-1234"]},
                    {"id": "PLT-1", "removeLabels": ["J3"]},
                    {"id": "PLT-1", "removeLabels": {"wip:optio": "Needs-operator"}},
                    {"id": "PLT-1", "patch": [{"op": "replace", "old_string": "a", "new_string": "b"}]},
                    {"id": "PLT-1", "patch": [{"op": "append", "text": "x"}, {"op": "prepend", "text": "y"}]}]
        wrong = [x for x in accepted if guard_rejects(x)] + [x for x in rejected if not guard_rejects(x)]
        if wrong:
            errors.append(f"engineering: garde save_issue differente de la politique attendue: {wrong}")
        # Static mirror only: provider key scope and actual CEL need runtime negatives.
        def comment_rejects(args):
            return not ("issueId" in args and "body" in args
                        and set(args) == {"issueId", "body"}
                        and isinstance(args["body"], str) and 0 < len(args["body"]) <= 4000)
        valid_comment = {"issueId": "PLT-1", "body": "Evidence: pending"}
        invalid_comments = [{}, {"body": "x"}, {"issueId": "PLT-1", "body": ""},
                            {"issueId": "PLT-1", "body": "x" * 4001},
                            {**valid_comment, "id": "existing"}, {**valid_comment, "parentId": "thread"},
                            {"projectId": "x", "body": "x"}]
        if comment_rejects(valid_comment) or not all(comment_rejects(x) for x in invalid_comments):
            errors.append("engineering: commentaire append-only invalide")

        # Le motif vient de la configuration elle-même : « matches » cherche une occurrence, non ancrée.
        marker = next((m[1] for g in processors
                       if (m := re.search(r'body\.matches\(r"(.*)"\)', " ".join(g.get("condition", "").split())))), None)

        def marker_rejects(body):
            return marker is not None and re.search(marker, body) is not None
        if marker_rejects("Fait manquant : Depot: kube-ops") or not all(marker_rejects(x) for x in
                ["optio-dispatch, blocage x", "voir OPTIO-triage [", "Reste : preuve RUNTIME", "reste: preuve",
                 "optio\\-triage [", "Reste \\: preuve", "optio&#45;triage [",
                 "Reste &colon; preuve RUNTIME", "Reste :&Tab;preuve", "Reste : [](x)preuve RUNTIME",
                 "Reste : pre<!---->uve RUNTIME", "optio[](x)-dispatch", "opt<!-- -->io-dispatch"]):
            errors.append("engineering: un commentaire ne doit pas porter un marqueur de la factory")

        def list_rejects(args):
            return not ("limit" in args and 1 <= int(args["limit"]) <= 10)
        if list_rejects({"limit": 10}) or not all(list_rejects(x) for x in [{}, {"limit": 0}, {"limit": 100}]):
            errors.append("engineering: list_applications et list_comments doivent exiger une limite de 1 a 10")
    targets = [t for be in route["backends"] for t in be["mcp"]["targets"]]
    # PLT-796 (D-2026-12-22-09): health and documents stay closed to Paul's new agent.
    if name == "paul-agent":
        served = {t["name"]: (t["mcp"]["host"], t.get("policies", {}).get("backendAuth", {})
                              .get("key", {}).get("value", {}).get("file")) for t in targets}
        ha_file = served.get("ha", (None, None))[1]
        if len(targets) != 3 or served != {**PAUL_AGENT_TARGETS, "ha": (PAUL_AGENT_TARGETS["ha"][0], ha_file)}:
            errors.append("paul-agent: seuls Home Assistant et Linear admis, ni SparkyFitness ni Paperless")
    if name == "paul-agent":
        meta = auth.get("resourceMetadata") or {}
        if set(claims) != {"exp", "sub", "aud", "iss"}:
            errors.append("paul-agent: claims exp, sub, aud et iss exiges sur chaque appel")
        if pol.get("localRateLimit") != [{"maxTokens": 120, "tokensPerFill": 120, "fillInterval": "60s", "type": "requests"}]:
            errors.append("paul-agent: limite de debit differente")
        if meta.get("resource") != "https://mcp.smadja.dev/paul-agent/mcp" \
                or meta.get("scopesSupported") != ["openid", "offline_access"] \
                or meta.get("bearerMethodsSupported") != ["header"]:
            errors.append("paul-agent: metadonnees de ressource differentes")
        if route["matches"] != [{"path": p} for p in ({"exact": "/paul-agent/mcp"},
                {"exact": "/.well-known/oauth-protected-resource/paul-agent/mcp"},
                {"pathPrefix": "/.well-known/oauth-authorization-server/paul-agent/mcp"})]:
            errors.append("paul-agent: chemins differents")
    if name == "engineering":
        expected_targets = {"linear": ("https://mcp.linear.app/mcp/readonly", "/secrets/engineering-linear/api-key"),
                            "linearwrite": ("https://mcp.linear.app/mcp", "/secrets/engineering-linear-write/api-key"),
                            "argo": ("http://argocd-mcp.agent-observers.svc.cluster.local:3000/mcp", "/secrets/engineering-argo/token"),
                            "github": ("https://api.githubcopilot.com/mcp/", "/secrets/engineering-github/token"),
                            "optio": ("http://optio-api.optio.svc.cluster.local:4000/api/mcp", "/secrets/engineering-optio/token"),
                            "rhdh": (RHDH_TARGET[0], RHDH_TARGET[1]["file"])}
        if len(targets) != len(expected_targets) or {t["name"] for t in targets} != set(expected_targets):
            errors.append("engineering: seuls Linear et observateurs lecture (Argo, GitHub, Optio) admis")
        for t in targets:
            expected = expected_targets.get(t["name"])
            value = t.get("policies", {}).get("backendAuth", {}).get("key", {}).get("value")
            if expected is None or t["mcp"]["host"] != expected[0] or value != {"file": expected[1]}:
                errors.append("engineering: endpoint/credential dedie different")
        github = next((t for t in targets if t["name"] == "github"), {})
        github_policies = github.get("policies", {})
        if (set(github_policies) != {"backendAuth", "http"}
                or set(github_policies.get("backendAuth", {})) != {"key"}
                or github_policies.get("http") != {"requestTimeout": "30s"}):
            errors.append("engineering: backendAuth et http doivent rester des politiques sœurs pour GitHub")
    if name == "optio":
        # Lecture seule : memes credentials amont lecture que l'ingenierie (deja montes), aucun autre.
        optio_targets = {t["name"]: (t["mcp"]["host"], t.get("policies", {}).get("backendAuth", {}).get("key", {}).get("value"))
                         for t in targets}
        if optio_targets != {"linear": ("https://mcp.linear.app/mcp/readonly", {"file": "/secrets/engineering-linear/api-key"}),
                             "github": ("https://api.githubcopilot.com/mcp/", {"file": "/secrets/engineering-github/token"}),
                             "rhdh": RHDH_TARGET}:
            errors.append("optio: seuls Linear lecture, GitHub lecture et RHDH lecture (jeton agent), credentials amont dedies a la lecture")
    if name == "claude-cloud":
        # Portail Cloudflare : observation seule, credentials amont lecture deja montes, aucune ecriture.
        cloud_targets = {t["name"]: (t["mcp"]["host"], t.get("policies", {}).get("backendAuth", {}).get("key", {}).get("value"))
                         for t in targets}
        if cloud_targets != {"argo": ("http://argocd-mcp.agent-observers.svc.cluster.local:3000/mcp", {"file": "/secrets/engineering-argo/token"}),
                             "optio": ("http://optio-api.optio.svc.cluster.local:4000/api/mcp", {"file": "/secrets/engineering-optio/token"}),
                             "rhdh": RHDH_TARGET}:
            errors.append("claude-cloud: seuls Argo CD, Optio et RHDH en lecture, credentials amont dedies a la lecture")
    for target in targets:
        value = target.get("policies", {}).get("backendAuth", {}).get("key", {}).get("value")
        if not isinstance(value, dict) or set(value) != {"file"}:
            errors.append(f"{name}: credential amont non lu d'un fichier ({target['name']})")
if len(audiences) != len(set(audiences)):
    errors.append("audience partagee entre profils")

entries = blueprint["entries"]
for name in oauth_names:
    client = f"mcp-{name}"
    providers = [e for e in entries if e["model"].endswith("oauth2provider") and e["attrs"].get("client_id") == client]
    apps = [e for e in entries if e["model"] == "authentik_core.application" and e["identifiers"].get("slug") == client]
    if len(providers) != 1 or len(apps) != 1:
        errors.append(f"{client}: provider ou application Authentik absent")
        continue
    attrs = providers[0]["attrs"]
    if attrs.get("client_type") != "public" or attrs.get("access_token_validity") != "minutes=5":
        errors.append(f"{client}: client public et jeton de 5 minutes exiges")
    if attrs.get("redirect_uris") != REDIRECTS.get(client):
        errors.append(f"{client}: redirections differentes des callbacks stricts declares")
    if set(attrs.get("grant_types") or []) - {"authorization_code", "refresh_token"}:
        errors.append(f"{client}: grant non admis")
    bindings = [e for e in entries if e["model"].endswith("policybinding") and e["identifiers"]["target"] == apps[0]["id"]]
    expected_owner = (["authentik_core.group", ["name", "hermes-engineering-owner"]]
                      if client == "mcp-engineering" else "mcp_owner_paul")
    if len(bindings) != 1 or bindings[0]["identifiers"].get("group") != expected_owner:
        errors.append(f"{client}: lie au seul groupe du proprietaire")

# The Engineering group is defined once in its own blueprint. Actual membership
# is a runtime acceptance gate (one member, Paul), not evidence from this test.
engineering_entries = yaml.load(open("k8s/infrastructure/auth/authentik/extra/blueprints/apps-hermes-engineering.yaml"), Loader)["entries"]
owner_groups = [e for e in engineering_entries + entries
                if e["model"] == "authentik_core.group"
                and e["identifiers"].get("name") == "hermes-engineering-owner"]
if len(owner_groups) != 1 or owner_groups[0]["attrs"].get("is_superuser") is not False:
    errors.append("engineering: unique groupe proprietaire non superuser requis")

def load(path):
    return [d for d in yaml.safe_load_all(open(path)) if d]

# The write key is separately mounted and must exist before the Deployment.
write_secrets = [d for d in load(f"{app}/external-secrets.yaml")
                 if d["metadata"]["name"] == "mcp-gateway-engineering-linear-write"]
if len(write_secrets) != 1 or write_secrets[0]["spec"]["data"] != [
        {"secretKey": "api-key", "remoteRef": {"key": "APP_MCP_GATEWAY_ENGINEERING_LINEAR_WRITE_KEY"}}] \
        or write_secrets[0]["metadata"]["annotations"].get("argocd.argoproj.io/sync-wave") != "-1":
    errors.append("engineering: secret ecriture distinct et sync-wave -1 requis")
deployment = load(f"{app}/deployment.yaml")[0]["spec"]["template"]["spec"]
if {"name": "engineering-linear-write", "secret": {
        "secretName": "mcp-gateway-engineering-linear-write", "defaultMode": 288}} not in deployment["volumes"]:
    errors.append("engineering: montage obligatoire du secret ecriture absent")
if {"name": "engineering-linear-write", "mountPath": "/secrets/engineering-linear-write",
        "readOnly": True} not in deployment["containers"][0]["volumeMounts"]:
    errors.append("engineering: montage du secret ecriture non read-only")

# Observe existing servers; do not expose credentials to Hermes or allow logs/mutations.
observer_docs = load(f"{app}/external-secrets.yaml")
for target, key in (("argo", "ARGOCD_MCP_AUTH_TOKEN"),):
    secret_name = f"mcp-gateway-engineering-{target}"
    secrets = [d for d in observer_docs if d["metadata"]["name"] == secret_name]
    if len(secrets) != 1 or secrets[0]["spec"]["data"] != [{"secretKey": "token", "remoteRef": {"key": key}}]:
        errors.append(f"engineering: credential inbound {target} incorrect")
    if {"name": f"engineering-{target}", "secret": {"secretName": secret_name, "defaultMode": 288}} not in deployment["volumes"]:
        errors.append(f"engineering: volume {target} absent")
    if {"name": f"engineering-{target}", "mountPath": f"/secrets/engineering-{target}", "readOnly": True} not in deployment["containers"][0]["volumeMounts"]:
        errors.append(f"engineering: montage {target} incorrect")
# Le jeton présenté par la gateway doit être celui que le serveur Argo MCP exige (MCP_AUTH_TOKEN).
argo_secret = load("k8s/infrastructure/controllers/argocd-mcp/externalsecret.yaml")[0]["spec"]["data"]
if not any(d["secretKey"] == "MCP_AUTH_TOKEN" and d["remoteRef"]["key"] == "ARGOCD_MCP_AUTH_TOKEN" for d in argo_secret):
    errors.append("engineering: jeton gateway et jeton serveur Argo differents")
argo = load("k8s/infrastructure/controllers/argocd-mcp/deployment.yaml")[0]
if not any(e.get("name") == "MCP_READ_ONLY" and str(e.get("value")).lower() == "true" for e in argo["spec"]["template"]["spec"]["containers"][0]["env"]):
    errors.append("engineering: Argo MCP read-only requis")

# GitHub App scope and rotation: never mount its private key.
docs = load(f"{app}/external-secrets.yaml")
generators = [d for d in docs if d["kind"] == "GithubAccessToken"]
if len(generators) != 1:
    errors.append("engineering: unique generateur GitHub requis")
else:
    spec = generators[0]["spec"]
    if (str(spec.get("appID")), str(spec.get("installID"))) != ("5313574", "171311133"):
        errors.append("engineering: App GitHub differente de l identite recyclee")
    if spec["permissions"] != {"contents": "read", "pull_requests": "read", "issues": "read", "checks": "read", "actions": "read"}:
        errors.append("engineering: permissions GitHub non read-only")
    if set(spec["repositories"]) != {"kube-ops", "agent-harness", "homelab-infra", "Atlas", "website", "ha-config", "mes-mots", "Orilue", "content-factory", "homelab", "dev-toolchain", "terraform-provider-polyfin", "terraform-provider-aiostreams"}:
        errors.append("engineering: perimetre GitHub different")
    if spec["auth"]["privateKey"]["secretRef"] != {"name": "mcp-gateway-engineering-github-app", "key": "private-key"}:
        errors.append("engineering: reference App incorrecte")
tokens = [d for d in docs if d["metadata"]["name"] == "mcp-gateway-engineering-github-token"]
if len(tokens) != 1 or tokens[0]["spec"]["refreshInterval"] != "20m" or tokens[0]["metadata"]["annotations"].get("argocd.argoproj.io/sync-wave") != "-1":
    errors.append("engineering: token GitHub non renouvelable ou ordre de sync incorrect")
if any(v.get("secret", {}).get("secretName") == "mcp-gateway-engineering-github-app" for v in deployment["volumes"]):
    errors.append("engineering: cle privee App montee")
if {"name": "engineering-github", "secret": {"secretName": "mcp-gateway-engineering-github-token", "defaultMode": 288}} not in deployment["volumes"]:
    errors.append("engineering: volume du token GitHub absent")
if {"name": "engineering-github", "mountPath": "/secrets/engineering-github", "readOnly": True} not in deployment["containers"][0]["volumeMounts"]:
    errors.append("engineering: montage token GitHub non read-only")

# Optio is observed through its native MCP, never a generic API or write tool.
optio_secrets = [d for d in load(f"{app}/external-secrets.yaml") if d["metadata"]["name"] == "mcp-gateway-engineering-optio"]
if len(optio_secrets) != 1 or optio_secrets[0]["spec"]["data"] != [
        {"secretKey": "token", "remoteRef": {"key": "APP_MCP_GATEWAY_ENGINEERING_OPTIO_READ_TOKEN"}}] or optio_secrets[0]["metadata"]["annotations"].get("argocd.argoproj.io/sync-wave") != "-1":
    errors.append("engineering: identite Optio dediee requise avant rollout")
if {"name": "engineering-optio", "secret": {"secretName": "mcp-gateway-engineering-optio", "defaultMode": 288}} not in deployment["volumes"]:
    errors.append("engineering: volume du token Optio absent")
if {"name": "engineering-optio", "mountPath": "/secrets/engineering-optio", "readOnly": True} not in deployment["containers"][0]["volumeMounts"]:
    errors.append("engineering: token Optio non read-only")
gateway_egress = load(f"{app}/network-policy.yaml")[0]["spec"]["egress"]
optio_ingress = next(d["spec"]["ingress"] for d in load("k8s/applications/platform/optio/networkpolicy.yaml") if d["metadata"]["name"] == "optio-api")
if {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "optio", "app": "optio-api"}}], "toPorts": [{"ports": [{"port": "4000", "protocol": "TCP"}]}]} not in gateway_egress:
    errors.append("engineering: egress Optio exact absent")
if {"fromEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "mcp-gateway", "app": "mcp-gateway"}}], "toPorts": [{"ports": [{"port": "4000", "protocol": "TCP"}]}]} not in optio_ingress:
    errors.append("engineering: ingress Optio exact absent")

# PLT-961: Optio agent pods reach the gateway on its service port only, both ways.
optio_agents = next(d["spec"]["egress"] for d in load("k8s/applications/platform/optio/networkpolicy.yaml") if d["metadata"]["name"] == "optio-agents")
if {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "mcp-gateway", "app": "mcp-gateway"}}], "toPorts": [{"ports": [{"port": "3000", "protocol": "TCP"}]}]} not in optio_agents:
    errors.append("optio: sortie des pods d'agent vers mcp-gateway:3000 absente")
gateway_ingress = load(f"{app}/network-policy.yaml")[0]["spec"]["ingress"]
if {"fromEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "optio", "managed-by": "optio"}}], "toPorts": [{"ports": [{"port": "3000", "protocol": "TCP"}]}]} not in gateway_ingress:
    errors.append("optio: entree de la passerelle depuis les pods d'agent absente")

# Cloudflare MCP portal: the homelab tunnel pods only, on the gateway port only.
if {"fromEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "cloudflared", "app": "cloudflared"}}], "toPorts": [{"ports": [{"port": "3000", "protocol": "TCP"}]}]} not in gateway_ingress:
    errors.append("claude-cloud: entree depuis les pods cloudflared du homelab absente ou differente")
if len(gateway_ingress) != 4:
    errors.append("entree de la passerelle : quatre sources revues (Gateway interne, monitoring, optio, cloudflared)")

http_route = load(f"{app}/http-route.yaml")
parents = [(p.get("name"), p.get("namespace")) for d in http_route for p in d["spec"]["parentRefs"]]
if parents != [("internal", "gateway")]:
    errors.append("la route doit rester sur la seule gateway interne")
if not re.search(r"image: \S+@sha256:[0-9a-f]{64}", open(f"{app}/deployment.yaml").read()):
    errors.append("image sans digest")

clusterwide = load("k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml")[0]
excluded = [v for e in clusterwide["spec"]["endpointSelector"]["matchExpressions"]
            if e["key"] == "k8s:io.kubernetes.pod.namespace" and e["operator"] == "NotIn" for v in e["values"]]
if "mcp-gateway" not in excluded:
    errors.append("la passerelle herite de la sortie clusterwide 10.0.0.0/8")

role = [d for d in load("k8s/applications/automation/hassio/eso-k8s-reader-rbac.yaml") if d["kind"] == "Role"]
if [r.get("resourceNames") for d in role for r in d["rules"]] != [["eso-k8s-sentinel-none", "ha-mcp-token"]]:
    errors.append("le lecteur Home Assistant doit nommer le seul jeton agent")
callers = [e.get("matchLabels") for d in load("k8s/optional/sparkyfitness/networkpolicy.yaml")
           if d["metadata"]["name"] == "sparkyfitness-server"
           for rule in d["spec"]["ingress"] for e in rule.get("fromEndpoints", [])]
if {"k8s:io.kubernetes.pod.namespace": "mcp-gateway", "app": "mcp-gateway"} not in callers:
    errors.append("SparkyFitness doit admettre la seule passerelle, par namespace et app")
# paperless-mcp logs the request URL and the response body on an HTTP error: never ingested.
alloy = open("k8s/infrastructure/monitoring/alloy/values.yaml").read()
pods = alloy[alloy.index('loki.process "pods"'):]
pods = pods[:pods.index("forward_to")]
if not re.search(r'stage\.match \{\s*selector = `\{namespace="paperless", pod=~"paperless-mcp-\.\*"\}`\s*action\s*= "drop"\s*\}', pods):
    errors.append("les journaux de paperless-mcp doivent etre ecartes avant tout envoi")
if 'exec node build/index.js --http --port 3000 >/dev/null 2>&1' not in open("k8s/applications/catalog/paperless/mcp.yaml").read():
    errors.append("paperless-mcp ne doit rien ecrire dans le journal du conteneur")
for error in errors:
    print(f"FAIL {error}", file=sys.stderr)
print("MCP_GATEWAY_CONTRACT=" + ("FAIL" if errors else f"PASS routes={len(routes)}"))
sys.exit(1 if errors else 0)
PY

# PLT-1056 : la garde de creation de ticket, jouee par la vraie passerelle epinglee. Configuration de la route
# paul-agent telle que dans config.yaml, sauf l'authentification OAuth (retiree), les amonts (factices, en local)
# et les fichiers de cle (factices). Aucun appel a Linear. Sans le binaire a cette version : NOT_TESTED.
#   AGENTGATEWAY_BIN=/chemin/agentgateway bash tests/harness/mcp-gateway-contract-test.sh
python3 - <<'PY'
import json, os, re, socket, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, yaml
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LABEL = "PAUL_AGENT_GATEWAY_GUARD"
app = "k8s/applications/platform/mcp-gateway"
pinned = re.search(r"image: cr\.agentgateway\.dev/agentgateway:v([0-9.]+)@", open(f"{app}/deployment.yaml").read()).group(1)
binary = os.environ.get("AGENTGATEWAY_BIN", "")


def not_tested(reason):
    print(f"{LABEL}=NOT_TESTED reason={reason} (agentgateway v{pinned} attendu dans AGENTGATEWAY_BIN)")
    sys.exit(0)


if not (binary and os.access(binary, os.X_OK)):
    not_tested("binaire_absent")
try:
    version = json.loads(subprocess.check_output([binary, "--version"], timeout=30))["version"]
except (OSError, ValueError, KeyError, subprocess.SubprocessError):
    not_tested("version_illisible")
if version != pinned:
    not_tested(f"version_{version}_differente")

TOOLS = ["list_issues", "get_issue", "list_comments", "save_issue", "save_comment", "delete_issue",
         "create_issue_label"]
RECEIVED = []  # (cible, outil, arguments) recus par les amonts factices


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        message = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if "id" not in message:
            self.send_response(202)
            self.end_headers()
            return
        method, result = message["method"], {}
        if method == "initialize":
            result = {"protocolVersion": message["params"]["protocolVersion"], "capabilities": {"tools": {}},
                      "serverInfo": {"name": "fake", "version": "1"}}
        elif method == "tools/list":
            result = {"tools": [{"name": t, "inputSchema": {"type": "object"}} for t in TOOLS]}
        elif method == "tools/call":
            RECEIVED.append((self.path[1:], message["params"]["name"], message["params"].get("arguments")))
            result = {"content": [{"type": "text", "text": "ok"}]}
        body = json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


fake = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
threading.Thread(target=fake.serve_forever, daemon=True).start()
work = tempfile.TemporaryDirectory()
key = os.path.join(work.name, "fake-key")
with open(key, "w") as f:
    f.write("fake")

config = yaml.safe_load(open(f"{app}/config.yaml"))
route = next(r for b in config["binds"] for l in b["listeners"] for r in l["routes"] if r["name"] == "paul-agent")
route = json.loads(json.dumps(route))  # copie sans les objets partages par les ancres YAML
del route["matches"], route["policies"]["mcpAuthentication"]
for target in route["backends"][0]["mcp"]["targets"]:
    target["mcp"]["host"] = f"http://127.0.0.1:{fake.server_address[1]}/{target['name']}"
    if "backendAuth" in target.get("policies", {}):
        target["policies"]["backendAuth"]["key"]["value"] = {"file": key}
port = free_port()
local = {"config": {**{f"{n}Addr": f"127.0.0.1:{free_port()}" for n in ("admin", "stats", "readiness")},
                    "logging": config["config"]["logging"]},
         "frontendPolicies": config["frontendPolicies"],  # journal d'acces tel que dans config.yaml
         "binds": [{"port": port, "listeners": [{"routes": [route]}]}]}
path = os.path.join(work.name, "config.json")
with open(path, "w") as f:
    json.dump(local, f)


def rpc(method, params):
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}/mcp", method="POST",
        data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(),
        headers={"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                 "MCP-Protocol-Version": "2025-06-18"})
    try:
        raw = urllib.request.urlopen(request, timeout=10).read().decode()
    except urllib.error.HTTPError as error:
        raw = error.read().decode()
    raw = next((line[5:] for line in raw.splitlines() if line.startswith("data:")), raw)
    try:
        return json.loads(raw)
    except ValueError:
        return {"error": raw}


held = {"team": "Platform", "title": "t", "description": "d", "labels": ["Needs-operator", "Attend:décision"]}
accepted = [held, {**held, "team": "PRD", "priority": 2}]
save = "linearwrite_save_issue"
refused = [(save, {k: v for k, v in held.items() if k != "labels"}),
           (save, {**held, "labels": []}),
           (save, {**held, "labels": ["Needs-operator"]}),
           (save, {**held, "labels": ["Attend:décision"]}),
           (save, {**held, "labels": held["labels"] + ["wip:optio"]}),
           (save, {**held, "labels": ["Needs-operator", "wip:optio"]}),
           (save, {**held, "labels": ["Needs-operator", "Needs-operator"]}),
           (save, {**held, "id": "PLT-1"}),
           (save, {"id": "PLT-1", "state": "Done"}),
           (save, {"id": "PLT-1", "removeLabels": ["Needs-operator"]}),
           ("linearwrite_save_comment", {"issueId": "PLT-1", "body": "x"}),
           ("linearwrite_delete_issue", {"id": "PLT-1"}),
           ("linearwrite_create_issue_label", {"name": "x"}),
           ("linear_save_issue", held)]
errors = []
log = open(os.path.join(work.name, "gateway.log"), "w+")
gateway = subprocess.Popen([binary, "-f", path], stdout=log, stderr=subprocess.STDOUT)
try:
    for _ in range(100):
        time.sleep(0.2)
        try:
            listing = rpc("tools/list", {})
            break
        except OSError:
            listing = {}
    names = {t["name"] for t in listing.get("result", {}).get("tools", [])}
    if {n for n in names if n.startswith("linearwrite_")} != {save}:
        errors.append(f"outils d'ecriture listes: {sorted(names)}")
    else:
        for arguments in accepted:
            before = len(RECEIVED)
            rpc("tools/call", {"name": save, "arguments": arguments})
            if RECEIVED[before:] != [("linearwrite", "save_issue", arguments)]:
                errors.append(f"creation marquee non transmise: {arguments}")
        for tool, arguments in refused:
            before = len(RECEIVED)
            answer = rpc("tools/call", {"name": tool, "arguments": arguments})
            rejected = "error" in answer or answer.get("result", {}).get("isError") is True  # garde : isError
            if len(RECEIVED) != before or not rejected:
                errors.append(f"appel non refuse: {tool} {arguments}")
        if len(RECEIVED) != len(accepted):
            errors.append(f"l'amont factice a recu {len(RECEIVED)} appels pour {len(accepted)} admis")
finally:
    gateway.terminate()
    gateway.wait(timeout=30)
    fake.shutdown()
log.seek(0)
entries = [json.loads(line) for line in log if line.startswith("{")]
written = [sorted(e.get("write_fields") or []) for e in entries if e.get("write_tool") == "save_issue" and e.get("http.status") == 200]
if written[:len(accepted)] != [sorted(a) for a in accepted]:  # outil et noms des champs, jamais les valeurs
    errors.append(f"journal d'acces sans l'outil ou les champs des creations: {written}")
if errors:
    log.seek(0)
    print(log.read()[-2000:], file=sys.stderr)
    for error in errors:
        print(f"FAIL {error}", file=sys.stderr)
    print(f"{LABEL}=FAIL")
    sys.exit(1)
print(f"{LABEL}=PASS agentgateway=v{version} admis={len(accepted)} refuses={len(refused)} "
      "appels_refuses_recus_par_l_amont=0 (amont factice, sans OAuth)")
PY
