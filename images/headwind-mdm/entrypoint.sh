#!/bin/sh
# PRD-196 : rend la configuration Headwind depuis l'environnement, puis lance Tomcat.
set -eu
umask 077

: "${PGHOST:?}" "${PGDATABASE:?}" "${PGUSER:?}" "${PGPASSWORD:?}" "${BASE_URL:?}" "${HEADWIND_ADMIN_PASSWORD:?}"
AGENT_VERSION=${AGENT_VERSION:-6.42}
ADMIN_EMAIL=${ADMIN_EMAIL:-admin@localhost}

mkdir -p /var/lib/headwind/files /var/lib/headwind/plugins

# Échappement pour un attribut XML, puis pour le remplacement sed.
esc() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/"/\&quot;/g' | sed -e 's/[\\&|]/\\&/g'
}
sed -e "s|_PGHOST_|$(esc "$PGHOST")|" -e "s|_PGDATABASE_|$(esc "$PGDATABASE")|" \
    -e "s|_PGUSER_|$(esc "$PGUSER")|" -e "s|_PGPASSWORD_|$(esc "$PGPASSWORD")|" \
    -e "s|_BASE_URL_|$(esc "$BASE_URL")|" \
    /opt/hmdm/context.xml > /usr/local/tomcat/conf/Catalina/localhost/ROOT.xml

# Script joué une seule fois par le serveur, sur une base vide. Le mot de passe admin n'y est
# jamais en clair : même empreinte que la console (SHA1 du MD5 majuscule, sel amont).
md5=$(printf '%s' "$HEADWIND_ADMIN_PASSWORD" | md5sum | cut -c1-32 | tr 'a-f' 'A-F')
hash=$(printf '%s' "${md5}5YdSYHyg2U" | sha1sum | cut -c1-40)
{
    sed -e "s|_ADMIN_EMAIL_|$ADMIN_EMAIL|g" -e "s|_HMDM_VERSION_|$AGENT_VERSION|g" \
        -e "s|_HMDM_APK_|hmdm-$AGENT_VERSION-os.apk|g" /opt/hmdm/hmdm_init.en.sql
    cat <<SQL

-- PRD-196 : aucun identifiant par défaut.
UPDATE users SET password='$hash', passwordReset=false, passwordResetToken=NULL WHERE id=1;
-- Les clés QR et le mot de passe appareil d'origine sont publics (dépôt amont).
UPDATE configurations SET qrcodekey=replace(gen_random_uuid()::text,'-',''),
    password=substr(replace(gen_random_uuid()::text,'-',''),1,12),
    pushoptions='polling',
    -- Famille : l'agent ne remplace pas le lanceur et ne s'accorde pas la localisation.
    rundefaultlauncher=true,
    apppermissions='DENYLOCATION';
UPDATE settings SET createnewdevices=false;
SQL
} > /tmp/init.sql
unset HEADWIND_ADMIN_PASSWORD md5 hash

exec catalina.sh run
