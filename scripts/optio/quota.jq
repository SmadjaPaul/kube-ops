# PLT-750 : reconnaissance d'un quota épuisé, partagée par la sélection et la reprise.
#
# Le verdict porte sur le seul message d'erreur d'une tâche. La fin de stderr
# (après « Agent stderr ») n'est jamais une cause : un grep ou un test peut y
# afficher la même chaîne. Les causes du runner Pi sont ancrées : en tête du
# message ou au début de sa dernière ligne non vide (événement « pi_runner_error »).
#
# Le module ne porte aucune décision : le budget de tentatives (sélecteur), la garde
# par réserve et le délai de reprise (dispatch) restent chez leurs propriétaires.

# Les causes écrites par le runner Pi (PLT-680, PLT-671).
def quota_pi_cause: "(rate_limited: gateway 429\\b|quota_exhausted:)";

# La même cause, en début de ligne : le runner écrit « Pi run aborted: » devant.
def quota_pi_line: "^\\s*(Pi run aborted: )?" + quota_pi_cause;

# La cause du fournisseur (Claude Code), dans la tête du message.
def quota_provider_cause: "usage limit|weekly limit|(^|[^0-9A-Za-z])429([^0-9A-Za-z]|$)";

# La tête du message : tout ce qui précède « Agent stderr ».
def quota_head: (split("Agent stderr")[0] // "");

# La cause du runner Pi, ancrée : tête du message ou dernière ligne non vide.
def quota_pi_anchored:
  (. // "" | tostring) as $m
  | (($m | quota_head) | test("^\\s*(Pi run aborted: )?" + quota_pi_cause))
    or (([$m | split("\n")[] | select(test("\\S"))] | last // "") as $last
        | ($last | test(quota_pi_line))
          or ($last | (try fromjson catch null)
              | type == "object" and .event == "pi_runner_error"
                and ((.message // "") | tostring | test(quota_pi_line))));

# Le fait commun : l'erreur est un échec de quota.
def quota_recognized:
  (. // "" | tostring) as $m
  | (($m | quota_head) | test(quota_provider_cause; "i")) or ($m | quota_pi_anchored);
