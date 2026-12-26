# shellcheck shell=bash disable=SC2154 # source par run.sh, qui definit work, net, postmill, enckey, sql et ia (ia.sh)
# PLT-1115 : la cle d'une personne va dans son seul espace, trouve par son identite Authentik. Vraie base Postmill,
# vraie image, comptes et cles factices. Appele par ia_scenario pendant que la ligne du homelab est posee (cle 2).

id_de() { printf 'p-%s' "$(printf 'ia-personne:%s' "$1" | sha256sum | cut -c1-12)"; } # <sub>
compte() { # <nom> <fournisseur> <sub> : un compte et son espace, comme a la premiere connexion
  sql "insert into \"Organization\"(id,name,\"updatedAt\") values ('$1','Meme nom',now());
    insert into \"User\"(id,email,\"providerName\",\"providerId\",\"updatedAt\") values ('$1','$1@example.com','$2','$3',now());
    insert into \"UserOrganization\"(id,\"userId\",\"organizationId\",\"updatedAt\") values ('$1','$1','$1',now())" >/dev/null
}
pose() { # <code du homelab> <code de sortie avec --attente> [<sub>=<numero de cle>=<code attendu>]...
  local homelab=$1 sortie=$2 attendu="" out rc=0 essai sub cle code
  shift 2
  rm -rf "$work/personnes"; mkdir "$work/personnes"
  for essai in "$@"; do
    IFS='=' read -r sub cle code <<<"$essai"
    [ -f "$work/llm-$cle" ] || openssl rand -hex 24 >"$work/llm-$cle"
    cp "$work/llm-$cle" "$work/personnes/$(id_de "$sub")"
    attendu+="POSTMILL_IA_PERSONNE=$(id_de "$sub"):$code"$'\n'
  done
  [ $# -gt 0 ] || attendu=$'POSTMILL_IA_PERSONNE=aucune\n'
  chmod -R a+rX "$work/personnes"
  out=$(DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill ENCRYPTION_KEY=$enckey LLM_API_KEY=$(cat "$work/llm-2") \
    docker run --rm --network "$net" --read-only --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges \
    -e DATABASE_URL -e ENCRYPTION_KEY -e LLM_API_KEY -e PERSONS_DIR=/personnes -v "$work/personnes:/personnes:ro" \
    -v "$PWD/k8s/applications/catalog/postmill:/patch:ro" \
    --entrypoint node "$postmill" /patch/register-ai.cjs --attente 2>&1) || rc=$?
  attendu=$({ printf '%s' "$attendu" | sort; echo "POSTMILL_IA=$homelab"; })
  [ "$out" = "$attendu" ] && [ "$rc" = "$sortie" ] ||
    { echo "FAIL attendu ($sortie) : $attendu"; echo "obtenu ($rc) : ${out:0:400}"; exit 1; }
  echo "OK personnes : ${*:-aucune} -> homelab $homelab, sortie $rc"
}
lignes() { sql "select * from \"AIOrgProviderConfig\" where \"organizationId\"='$1' order by id"; } # <organisation>
egal() { [ "$2" = "$3" ] || { echo "FAIL $1"; exit 1; }; echo "OK $1"; }

personnes_scenario() {
  local homelab avant ligne
  echo "== Cle par personne (PLT-1115)"
  homelab=$(sql "select \"organizationId\" from \"AIOrgProviderConfig\" where identifier='openai-compatible'")
  avant=$(lignes "$homelab")
  # Meme nom affiche et meme `sub` dans un compte local : ce n'est pas une identite Authentik.
  compte leurre LOCAL sub-a
  pose INCHANGE 1 sub-a=10=PERSONNE_ABSENTE
  egal "compte local de meme sub : aucune cle" "$(lignes leurre)" ""
  compte alice GENERIC sub-a
  compte bob GENERIC sub-b
  pose INCHANGE 1 sub-a=10=AJOUTE_PRINCIPAL sub-inconnu=11=PERSONNE_ABSENTE
  egal "espaces de bob et du leurre : aucune cle" "$(lignes bob)$(lignes leurre)" ""
  egal "modeles par defaut de la personne" \
    "$(sql "select string_agg(category || ':' || model, ',' order by category) from \"OrgDefaultModel\" where \"organizationId\"='alice'")" \
    "high-reasoning:text/strong,low-reasoning:text/fast,text-to-image:chatgpt-image-latest,workflow:text/fast"
  ligne=$(lignes alice)
  pose INCHANGE 0 sub-a=10=INCHANGE
  egal "relance : ni doublon ni changement" "$(lignes alice)" "$ligne"
  pose INCHANGE 0 sub-a=12=CLE_MISE_A_JOUR sub-b=13=AJOUTE_PRINCIPAL
  egal "ligne du homelab intacte" "$(lignes "$homelab")" "$avant"

  # Bob recopie chez lui la ligne d'alice, marque comprise : elle ne vaut rien et n'est pas remplacee.
  sql "delete from \"AIOrgProviderConfig\" where \"organizationId\"='bob';
    create temp table t as select * from \"AIOrgProviderConfig\" where \"organizationId\"='alice';
    update t set id='vol', \"organizationId\"='bob'; insert into \"AIOrgProviderConfig\" select * from t" >/dev/null
  pose INCHANGE 0 sub-b=13=REGLAGE_MANUEL
  # La marque d'une personne n'attire jamais la cle du homelab.
  sql "create table garde as select * from \"AIOrgProviderConfig\" where \"organizationId\"='$homelab' and identifier='openai-compatible';
    delete from \"AIOrgProviderConfig\" where id in (select id from garde)" >/dev/null
  pose PLUSIEURS_ORGANISATIONS 0 sub-a=12=INCHANGE
  egal "homelab sans ligne : rien pose ailleurs" "$(sql "select count(*) from \"AIOrgProviderConfig\" where identifier='openai-compatible'")" 2
  sql "insert into \"AIOrgProviderConfig\" select * from garde; drop table garde" >/dev/null

  # Espace partage, personne dans deux espaces, acces coupe, espace du homelab : aucune cle.
  ligne=$(lignes alice)
  sql "insert into \"UserOrganization\"(id,\"userId\",\"organizationId\",\"updatedAt\") values ('invite','bob','alice',now())" >/dev/null
  pose INCHANGE 0 sub-a=14=ESPACE_PARTAGE sub-b=13=ESPACE_MULTIPLE
  sql "delete from \"UserOrganization\" where id='invite'; update \"UserOrganization\" set disabled=true where id='alice'" >/dev/null
  pose INCHANGE 1 sub-a=14=PERSONNE_ABSENTE
  egal "refus : ligne d'alice inchangee" "$(lignes alice)" "$ligne"
  sql "create table garde as select u.id, u.\"providerName\", u.\"providerId\" from \"User\" u join \"UserOrganization\" o on o.\"userId\"=u.id where o.\"organizationId\"='$homelab';
    update \"User\" set \"providerName\"='GENERIC', \"providerId\"='sub-h' where id in (select id from garde)" >/dev/null
  pose INCHANGE 0 sub-h=15=ESPACE_DU_HOMELAB
  sql "update \"User\" u set \"providerName\"=g.\"providerName\", \"providerId\"=g.\"providerId\" from garde g where g.id=u.id; drop table garde" >/dev/null

  # Boucle d'attente, etat inchange : une seule ecriture en trois essais ; un etat nouveau est ecrit.
  rm -rf "$work/personnes"; mkdir "$work/personnes"; chmod a+rX "$work/personnes"
  egal "attente : etat inchange ecrit une fois, nouvel etat ecrit" "$(DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill ENCRYPTION_KEY=$enckey \
    LLM_API_KEY=$(cat "$work/llm-2") docker run --rm --network "$net" --read-only --user 1000:1000 --cap-drop ALL \
    -e DATABASE_URL -e ENCRYPTION_KEY -e LLM_API_KEY -v "$work/personnes:/personnes:ro" \
    -v "$PWD/k8s/applications/catalog/postmill:/patch:ro" --entrypoint sh "$postmill" -c \
    'for i in 1 2 3; do PERSONS_DIR=/personnes node /patch/register-ai.cjs --attente; done; node /patch/register-ai.cjs --attente; echo $?')" \
    $'POSTMILL_IA_PERSONNE=aucune\nPOSTMILL_IA=INCHANGE\nPOSTMILL_IA=INCHANGE\n0'

  # Dossier vide (Secret pas encore copie, ou declaration retiree) : le script ne repose rien et reessaie ; la passerelle refuse la cle (agentgateway-personne-test.sh).
  pose INCHANGE 1
  egal "declaration retiree : rien repose" "$(lignes alice)" "$ligne"
  egal "ligne du homelab intacte a la fin" "$(lignes "$homelab")" "$avant"
  sql "delete from \"Organization\" where id in ('leurre','alice','bob')" >/dev/null
  sql "delete from \"User\" where id in ('leurre','alice','bob')" >/dev/null
}
