# PLT-693 : Optio 0.26.4 écrit OPTIO_CREDENTIAL_SECRET en valeur littérale dans la
# spécification de ses pods (namespace optio) ; le gabarit se retrouve dans les
# statefulsets, les controllerrevisions (.data) et les listes. La clé, propre à une
# portée (espace de travail, propriétaire, dépôt), rend un jeton GitHub en écriture.
#
# scripts/kubectl-ro.sh applique ce filtre à toute sortie -o json dont la portée peut
# inclure le namespace optio. Il agit sur TOUT objet, quel que soit son namespace ou
# son type, à toute profondeur :
#   - toute clé `env` : tableau -> seuls `name` et `valueFrom` restent ; objet -> valeurs
#     remplacées ; scalaire -> remplacé ;
#   - l'annotation kubectl.kubernetes.io/last-applied-configuration (JSON en chaîne,
#     opaque pour le filtre) est remplacée.
# Les noms de variables et les références (valueFrom) restent lisibles.
def redacted: "<retiré par kubectl-ro (PLT-693)>";
def scrub_env:
  if type == "array" then
    map(if type == "object" then with_entries(select(.key == "name" or .key == "valueFrom")) else empty end)
  elif type == "object" then with_entries(.value = redacted)
  elif . == null then null
  else redacted end;

walk(
  if type == "object" then
    (if has("env") then .env |= scrub_env else . end)
    | (if (.annotations? | type) == "object" and (.annotations | has("kubectl.kubernetes.io/last-applied-configuration"))
       then .annotations["kubectl.kubernetes.io/last-applied-configuration"] = redacted
       else . end)
  else . end
)
