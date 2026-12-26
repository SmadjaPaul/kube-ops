# shellcheck shell=bash disable=SC2154 # source par run.sh, qui definit work, net, postmill, enckey, sql et ia (ia.sh)
# PLT-1115 : la cle d'une personne va dans son seul espace, trouve par son identite Authentik. Vraie base Postmill,
# vraie image, comptes et cles factices. Appele par ia_scenario pendant que la ligne du homelab est posee (cle 2).

id_de() { printf 'p-%s' "$(printf 'ia-personne:%s' "$1" | sha256sum | cut -c1-12)"; } # <sub>
compte() { # <nom> <fournisseur> <sub> : un compte et son espace, comme a la premiere connexion
  sql "insert into \"Organization\"(id,name,\"updatedAt\") values ('$1','Meme nom',now());
    insert into \"User\"(id,email,\"providerName\",\"providerId\",\"updatedAt\") values ('$1','$1@example.com','$2','$3',now());
    insert into \"UserOrganization\"(id,\"userId\",\"organizationId\",\"updatedAt\") values ('$1','$1','$1',now())" >/dev/null
}
pose() { # <code du homelab> [-<sub> cle retiree d'un espace | -:<code d'un retrait en echec>]... [<sub>=<numero de cle>=<code attendu>]...
  local homelab=$1 cas="${*:2}" attendu="" out rc=0 essai sub cle code
  shift
  rm -rf "$work/personnes"; mkdir "$work/personnes"
  while [[ "${1:-}" == -* ]]; do
    [[ "$1" == -:* ]] && attendu+="POSTMILL_IA_RETRAIT=${1#-:}"$'\n' || attendu+="POSTMILL_IA_RETRAIT=$(id_de "${1#-}")"$'\n'
    shift
  done
  for essai in "$@"; do
    IFS='=' read -r sub cle code <<<"$essai"
    [ -f "$work/llm-$cle" ] || openssl rand -hex 24 >"$work/llm-$cle"
    cp "$work/llm-$cle" "$work/personnes/$(id_de "$sub")"
    [ -z "$code" ] || attendu+="POSTMILL_IA_PERSONNE=$(id_de "$sub"):$code"$'\n' # code vide : personne non traitee
  done
  [ $# -gt 0 ] || attendu+=$'POSTMILL_IA_PERSONNE=aucune\n'
  chmod -R a+rX "$work/personnes"
  out=$(DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill ENCRYPTION_KEY=$enckey LLM_API_KEY=$(cat "$work/llm-2") \
    docker run --rm --network "$net" --read-only --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges \
    -e DATABASE_URL -e ENCRYPTION_KEY -e LLM_API_KEY -e PERSONS_DIR=/personnes -v "$work/personnes:/personnes:ro" \
    -v "$PWD/k8s/applications/catalog/postmill:/patch:ro" \
    --entrypoint node "$postmill" /patch/register-ai.cjs --attente 2>&1) || rc=$?
  # Sortie 1 : tant que PERSONS_DIR est defini, la boucle d'attente continue.
  attendu=$({ printf '%s' "$attendu"; echo "POSTMILL_IA=$homelab"; } | sort)
  [ "$(sort <<<"$out")" = "$attendu" ] && [ "$rc" = 1 ] ||
    { echo "FAIL attendu (1) : $attendu"; echo "obtenu ($rc) : ${out:0:400}"; exit 1; }
  echo "OK personnes : ${cas:-aucune} -> homelab $homelab"
}
membre() { sql "insert into \"UserOrganization\"(id,\"userId\",\"organizationId\",\"updatedAt\") values ('$1-$2','$1','$2',now())" >/dev/null; } # <compte> <organisation>
depart() { sql "delete from \"UserOrganization\" where \"userId\"='$1' and \"organizationId\"='$2'" >/dev/null; }
actives() { # <sub> : espaces ou la cle de cette personne est encore dans une ligne (sauf la copie posee en base chez bob)
  sql "select string_agg(\"organizationId\", ',' order by \"organizationId\") from \"AIOrgProviderConfig\" where id<>'vol' and credentials is not null and \"extraConfig\" like '%\"$(id_de "$1")\"%'"
}
defauts() { sql "select string_agg(category || ':' || model, ',' order by category) from \"OrgDefaultModel\" where \"organizationId\"='$1'"; }
lignes() { sql "select * from \"AIOrgProviderConfig\" where \"organizationId\"='$1' order by id"; } # <organisation>
etat() { sql "select enabled, \"isActive\", credentials is null from \"AIOrgProviderConfig\" where \"organizationId\"='$1' and identifier='openai-compatible'"; }
lu_par_postmill() { # <configure ?> : l'espace dora, lu par Postmill en marche avec le compte du banc, invite le temps de la lecture
  [ -n "${jwt:-}" ] || { echo "SAUTE lecture par Postmill : pas de Postmill en marche"; return; }
  sql "insert into \"UserOrganization\"(id,\"userId\",\"organizationId\",\"roleId\",\"updatedAt\") select 'lecteur',\"userId\",'dora',\"roleId\",now() from \"UserOrganization\" where \"organizationId\"='$homelab'" >/dev/null
  egal "lu par Postmill : configure, actif, principal = $1" "$(api -H "auth: $jwt" -H "showorg: dora" "$pm/api/settings/ai/config" |
    jq -c '[.providers[] | select(.identifier == "openai-compatible") | .isConfigured, .enabled, .isActive]')" "[$1,$1,$1]"
  egal "lu par Postmill : modeles par defaut servis par nous = $1" "$(api -H "auth: $jwt" -H "showorg: dora" "$pm/api/settings/ai/defaults" |
    jq -c '[.categories[] | select(.providerId == "openai-compatible")] | length > 0')" "$1"
  sql "delete from \"UserOrganization\" where id='lecteur'" >/dev/null
}
egal() { [ "$2" = "$3" ] || { echo "FAIL $1"; exit 1; }; echo "OK $1"; }

personnes_scenario() {
  local homelab avant ligne
  echo "== Cle par personne (PLT-1115)"
  homelab=$(sql "select \"organizationId\" from \"AIOrgProviderConfig\" where identifier='openai-compatible'")
  avant=$(lignes "$homelab")
  # Meme nom affiche et meme `sub` dans un compte local : ce n'est pas une identite Authentik.
  compte leurre LOCAL sub-a
  pose INCHANGE sub-a=10=PERSONNE_ABSENTE
  egal "compte local de meme sub : aucune cle" "$(lignes leurre)" ""
  compte alice GENERIC sub-a
  compte bob GENERIC sub-b
  pose INCHANGE sub-a=10=AJOUTE_PRINCIPAL sub-inconnu=11=PERSONNE_ABSENTE
  egal "espaces de bob et du leurre : aucune cle" "$(lignes bob)$(lignes leurre)" ""
  egal "modeles par defaut de la personne" \
    "$(defauts alice)" \
    "high-reasoning:text/strong,low-reasoning:text/fast,text-to-image:chatgpt-image-latest,workflow:text/fast"
  ligne=$(lignes alice)
  pose INCHANGE sub-a=10=INCHANGE
  egal "relance : ni doublon ni changement" "$(lignes alice)" "$ligne"
  pose INCHANGE sub-a=12=CLE_MISE_A_JOUR sub-b=13=AJOUTE_PRINCIPAL
  egal "ligne du homelab intacte" "$(lignes "$homelab")" "$avant"

  # Bob recopie chez lui la ligne d'alice, marque comprise : elle ne vaut rien et n'est pas remplacee.
  sql "delete from \"AIOrgProviderConfig\" where \"organizationId\"='bob';
    create temp table t as select * from \"AIOrgProviderConfig\" where \"organizationId\"='alice';
    update t set id='vol', \"organizationId\"='bob'; insert into \"AIOrgProviderConfig\" select * from t" >/dev/null
  pose INCHANGE sub-a=12=INCHANGE sub-b=13=REGLAGE_MANUEL
  # La marque d'une personne n'attire jamais la cle du homelab.
  sql "create table garde as select * from \"AIOrgProviderConfig\" where \"organizationId\"='$homelab' and identifier='openai-compatible';
    delete from \"AIOrgProviderConfig\" where id in (select id from garde)" >/dev/null
  pose PLUSIEURS_ORGANISATIONS sub-a=12=INCHANGE
  egal "homelab sans ligne : rien pose ailleurs" "$(sql "select count(*) from \"AIOrgProviderConfig\" where identifier='openai-compatible'")" 2
  sql "insert into \"AIOrgProviderConfig\" select * from garde; drop table garde" >/dev/null

  # Depart vers un autre espace, un nouveau membre arrive dans l'ancien : la ligne posee suit la personne.
  compte carol GENERIC sub-c
  compte dora GENERIC sub-d
  depart dora dora; depart alice alice; membre alice dora; membre carol alice
  sql "insert into \"OrgDefaultModel\"(id,\"organizationId\",domain,category,\"providerId\",model,\"updatedAt\") values ('choix','alice','ai','vision','openai-compatible','choix-manuel',now())" >/dev/null
  pose INCHANGE -sub-a sub-a=12=AJOUTE_PRINCIPAL sub-b=13=REGLAGE_MANUEL
  egal "depart : cle active dans le nouvel espace seulement" "$(actives sub-a)" dora
  egal "depart : ancienne ligne videe et desactivee" "$(etat alice)" "f|f|t"
  egal "depart : modeles par defaut gardes, sans effet sur une ligne videe" "$(defauts alice)" \
    "high-reasoning:text/strong,low-reasoning:text/fast,text-to-image:chatgpt-image-latest,vision:choix-manuel,workflow:text/fast"
  ligne=$(lignes dora)$(lignes alice)
  pose INCHANGE sub-a=12=INCHANGE
  egal "depart, relance : rien ne change" "$(lignes dora)$(lignes alice)" "$ligne"

  # Espace devenu partage : cle retiree, et Postmill en marche relit la ligne sans redemarrage. De nouveau seule : cle remise.
  # Entre-temps, la personne a choisi un autre modele chez notre fournisseur : ce choix survit au retrait et a la repose.
  lu_par_postmill true
  sql "update \"OrgDefaultModel\" set model='text/strong' where \"organizationId\"='dora' and category='low-reasoning'" >/dev/null
  membre carol dora
  pose INCHANGE -sub-a sub-a=12=ESPACE_PARTAGE
  egal "partage : cle active nulle part" "$(actives sub-a)" ""
  lu_par_postmill false
  pose INCHANGE sub-a=12=ESPACE_PARTAGE
  depart carol dora
  pose INCHANGE sub-a=12=AJOUTE_PRINCIPAL
  egal "de nouveau seule : une ligne active, principale" "$(etat dora)" "t|t|f"
  egal "de nouveau seule : modeles gardes, choix de la personne compris" "$(defauts dora)" \
    "high-reasoning:text/strong,low-reasoning:text/strong,text-to-image:chatgpt-image-latest,workflow:text/fast"

  # Deux espaces, puis retour dans le premier seulement : sa ligne videe est reprise, sans doublon.
  membre alice alice
  pose INCHANGE -sub-a sub-a=12=ESPACE_MULTIPLE
  depart alice dora; depart carol alice
  pose INCHANGE sub-a=14=AJOUTE_PRINCIPAL
  egal "retour : une seule ligne dans l'ancien espace" "$(actives sub-a) $(etat alice)" "alice t|t|f"

  # Retrait en echec (la base refuse de vider la ligne) : rien n'est pose dans le nouvel espace. Puis tout reprend seul.
  # La personne avait desactive la ligne : apres un retrait et une repose, elle le reste.
  sql "update \"AIOrgProviderConfig\" set enabled=false where \"organizationId\"='alice';
    create function refus() returns trigger language plpgsql as \$\$ begin raise exception 'banc'; end \$\$;
    create trigger refus before update on \"AIOrgProviderConfig\" for each row when (new.credentials is null) execute function refus()" >/dev/null
  depart alice alice; membre alice dora
  ligne=$(lignes alice)$(lignes dora)
  pose INCHANGE -:ECHEC_INCONNU sub-a=14=
  egal "retrait en echec : rien n'est pose" "$(lignes alice)$(lignes dora)" "$ligne"
  sql "drop trigger refus on \"AIOrgProviderConfig\"; drop function refus" >/dev/null
  pose INCHANGE -sub-a sub-a=14=AJOUTE_PRINCIPAL
  depart alice dora; membre alice alice
  pose INCHANGE -sub-a sub-a=14=AJOUTE_PRINCIPAL
  egal "ligne desactivee par la personne : reste desactivee" "$(actives sub-a) $(etat alice)" "alice f|t|f"
  sql "update \"AIOrgProviderConfig\" set enabled=true where \"organizationId\"='alice'" >/dev/null

  # Cle saisie a la main dans la ligne posee : jamais retiree, jamais remplacee. De meme dans une ligne videe.
  sql "create table garde as select * from \"AIOrgProviderConfig\" where \"organizationId\"='alice'" >/dev/null
  sql "update \"AIOrgProviderConfig\" set credentials=(select credentials from \"AIOrgProviderConfig\" where \"organizationId\"='$homelab' and identifier='openai-compatible') where \"organizationId\"='alice'" >/dev/null
  ligne=$(lignes alice); membre carol alice
  pose INCHANGE sub-a=14=ESPACE_PARTAGE
  depart carol alice
  pose INCHANGE sub-a=14=REGLAGE_MANUEL
  egal "cle saisie a la main : intacte" "$(lignes alice)" "$ligne"
  # Restauration d'une base ancienne : la cle d'avant est remplacee.
  sql "delete from \"AIOrgProviderConfig\" where \"organizationId\"='alice'; insert into \"AIOrgProviderConfig\" select * from garde; drop table garde" >/dev/null
  pose INCHANGE sub-a=12=CLE_MISE_A_JOUR

  # Acces coupe ; personne plus declaree alors qu'une autre l'est ; espace du homelab.
  sql "update \"UserOrganization\" set disabled=true where \"userId\"='alice'" >/dev/null
  pose INCHANGE -sub-a sub-a=12=PERSONNE_ABSENTE
  sql "update \"UserOrganization\" set disabled=false where \"userId\"='alice'" >/dev/null
  pose INCHANGE sub-a=12=AJOUTE_PRINCIPAL
  pose INCHANGE -sub-a sub-b=13=REGLAGE_MANUEL
  pose INCHANGE sub-a=12=AJOUTE_PRINCIPAL
  sql "create table garde as select u.id, u.\"providerName\", u.\"providerId\" from \"User\" u join \"UserOrganization\" o on o.\"userId\"=u.id where o.\"organizationId\"='$homelab';
    update \"User\" set \"providerName\"='GENERIC', \"providerId\"='sub-h' where id in (select id from garde)" >/dev/null
  pose INCHANGE sub-a=12=INCHANGE sub-h=15=ESPACE_DU_HOMELAB
  sql "update \"User\" u set \"providerName\"=g.\"providerName\", \"providerId\"=g.\"providerId\" from garde g where g.id=u.id; drop table garde" >/dev/null

  # Dossier vide : le Secret n'est peut-etre pas encore copie, la cle reste. Mais un espace partage suffit a la retirer.
  ligne=$(lignes alice)
  pose INCHANGE
  egal "dossier vide : ligne gardee" "$(lignes alice)" "$ligne"
  membre carol alice
  pose INCHANGE -sub-a
  depart carol alice
  pose INCHANGE sub-a=12=AJOUTE_PRINCIPAL

  # Boucle d'attente, etat inchange : une seule ecriture en trois essais ; un etat nouveau est ecrit. PERSONS_DIR absent :
  # plus personne n'est declare, la cle est retiree et la boucle peut dormir (0).
  rm -rf "$work/personnes"; mkdir "$work/personnes"; chmod a+rX "$work/personnes"
  egal "attente : etat inchange ecrit une fois, nouvel etat ecrit" "$(DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill ENCRYPTION_KEY=$enckey \
    LLM_API_KEY=$(cat "$work/llm-2") docker run --rm --network "$net" --read-only --user 1000:1000 --cap-drop ALL \
    -e DATABASE_URL -e ENCRYPTION_KEY -e LLM_API_KEY -v "$work/personnes:/personnes:ro" \
    -v "$PWD/k8s/applications/catalog/postmill:/patch:ro" --entrypoint sh "$postmill" -c \
    'for i in 1 2 3; do PERSONS_DIR=/personnes node /patch/register-ai.cjs --attente; done; node /patch/register-ai.cjs --attente; echo $?')" \
    $'POSTMILL_IA_PERSONNE=aucune\nPOSTMILL_IA=INCHANGE\nPOSTMILL_IA_RETRAIT='"$(id_de sub-a)"$'\nPOSTMILL_IA=INCHANGE\n0'
  egal "plus personne de declare : cle retiree" "$(actives sub-a)" ""
  egal "ligne du homelab intacte a la fin" "$(lignes "$homelab")" "$avant"
  sql "delete from \"Organization\" where id in ('leurre','alice','bob','carol','dora')" >/dev/null
  sql "delete from \"User\" where id in ('leurre','alice','bob','carol','dora')" >/dev/null
}
