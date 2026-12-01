# PLT-693 : le namespace optio porte, dans la spécification de ses pods, la clé
# OPTIO_CREDENTIAL_SECRET en valeur littérale (Optio 0.26.4, POD_ENV_KEYS) : la lire
# donne le secret qui ouvre le point d'entrée interne d'Optio, donc un jeton GitHub
# en écriture sur le dépôt du pod.
#
# Ce filtre retire toute valeur d'environnement des objets du namespace optio : les
# noms de variables et les références (valueFrom) restent lisibles, aucune valeur ne
# sort. Les autres namespaces ne sont pas touchés.
def strip_env_values:
  walk(if type == "object" and (.env? | type) == "array" then .env |= map(del(.value)) else . end);

if (.kind? == "List") or ((.items? | type) == "array") then
  .items |= map(if .metadata.namespace? == "optio" then strip_env_values else . end)
else
  if .metadata.namespace? == "optio" then strip_env_values else . end
end
