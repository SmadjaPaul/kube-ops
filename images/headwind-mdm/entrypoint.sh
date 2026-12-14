#!/bin/sh
# PRD-196 : rend la configuration Headwind depuis l'environnement, puis lance Tomcat.
set -eu
umask 077

: "${PGHOST:?}" "${PGDATABASE:?}" "${PGUSER:?}" "${PGPASSWORD:?}" "${BASE_URL:?}" "${HEADWIND_ADMIN_PASSWORD:?}"
AGENT_VERSION=${AGENT_VERSION:-6.42}
ADMIN_EMAIL=${ADMIN_EMAIL:-admin@localhost}
PGSSLMODE=${PGSSLMODE:-require}

mkdir -p /var/lib/headwind/files /var/lib/headwind/plugins

# hash.secret : l'agent Community ne vérifie aucune signature serveur (secure.enrollment=0).
# Une valeur aléatoire ferme le dépôt d'APK public, ouvert à qui connaît la constante amont.
hash_secret=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')

# Échappement pour un attribut XML, puis pour le remplacement sed.
esc() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/"/\&quot;/g' | sed -e 's/[\\&|]/\\&/g'
}
sed -e "s|_PGHOST_|$(esc "$PGHOST")|" -e "s|_PGDATABASE_|$(esc "$PGDATABASE")|" \
    -e "s|_PGUSER_|$(esc "$PGUSER")|" -e "s|_PGPASSWORD_|$(esc "$PGPASSWORD")|" \
    -e "s|_PGSSLMODE_|$(esc "$PGSSLMODE")|" -e "s|_HASH_SECRET_|$hash_secret|" \
    -e "s|_BASE_URL_|$(esc "$BASE_URL")|" \
    /opt/hmdm/context.xml > /usr/local/tomcat/conf/Catalina/localhost/ROOT.xml

# Script joué par le serveur, une fois, sur une base vide. Le mot de passe admin n'y est
# jamais en clair : empreinte de PasswordUtil.java amont, SHA1(MD5 majuscule + sel).
# smoke-test.sh prouve en CI la connexion, et ready.sh refuse un serveur qui accepte admin/admin.
md5=$(printf '%s' "$HEADWIND_ADMIN_PASSWORD" | md5sum | cut -c1-32 | tr 'a-f' 'A-F')
hash=$(printf '%s' "${md5}5YdSYHyg2U" | sha1sum | cut -c1-40)
{
    sed -e "s|_ADMIN_EMAIL_|$ADMIN_EMAIL|g" -e "s|_HMDM_VERSION_|$AGENT_VERSION|g" \
        -e "s|_HMDM_APK_|hmdm-$AGENT_VERSION-os.apk|g" /opt/hmdm/hmdm_init.en.sql
    cat <<SQL

-- PRD-196 : un seul compte attendu ; sinon tout le script échoue.
DO \$check\$ BEGIN
    IF (SELECT count(*) FROM users) <> 1
       OR NOT EXISTS (SELECT 1 FROM users WHERE id = 1 AND login = 'admin') THEN
        RAISE EXCEPTION 'PRD-196: comptes inattendus';
    END IF;
END \$check\$;
UPDATE users SET password='$hash', passwordReset=false, passwordResetToken=NULL
    WHERE id=1 AND login='admin';
-- Les clés QR et le mot de passe appareil d'origine sont publics (dépôt amont).
UPDATE configurations SET qrcodekey=replace(gen_random_uuid()::text,'-',''),
    password=substr(replace(gen_random_uuid()::text,'-',''),1,12),
    pushoptions='polling',
    -- Famille : mode arriere-plan ; les applications installees demandent leurs permissions
    rundefaultlauncher=true,
    apppermissions='ASKALL';
UPDATE settings SET createnewdevices=false;
-- Garde-fou : plus de commande a distance (reboot, commande, desinstallation, fichiers) par
-- /rest/private/push ni le plugin push. La synchronisation ne controle pas ces permissions.
-- Un administrateur peut les rendre par la console : ce n'est pas une frontiere.
DELETE FROM userrolepermissions WHERE permissionid IN (SELECT id FROM permissions
    WHERE name IN ('push_api', 'plugin_push_send', 'plugin_push_delete'));
SQL
} > /tmp/init.sql
# Tomcat n'a pas besoin de ces valeurs dans son environnement.
unset HEADWIND_ADMIN_PASSWORD PGPASSWORD md5 hash hash_secret

exec catalina.sh run
