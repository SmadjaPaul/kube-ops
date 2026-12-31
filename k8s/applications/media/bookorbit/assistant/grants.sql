\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '10s';
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
CREATE SCHEMA IF NOT EXISTS mes_applications;
CREATE TABLE IF NOT EXISTS mes_applications.cle_assistant (
  user_id integer PRIMARY KEY, key_id integer NOT NULL, key_hash text NOT NULL);

-- Jeton BookOrbit 3.13.0 (server/src/modules/api-key/api-key-token.ts) : « bok_ » + 43 caracteres base 62 + somme CRC32 en
-- 6 caractères base 62. Le secret est le nombre sha256(graine:bookorbit:sujet) lu en hexadécimal (62^43 > 2^256). Le traducteur
-- de la passerelle (traducteur.py) fait le même calcul : les deux doivent rester identiques.
CREATE OR REPLACE FUNCTION mes_applications.base62(v numeric, n integer) RETURNS text
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $fn$
DECLARE
  alphabet constant text := '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
  out text := ''; rest numeric := v;
BEGIN
  WHILE rest > 0 LOOP
    out := substr(alphabet, (rest % 62)::integer + 1, 1) || out;
    rest := div(rest, 62::numeric);
  END LOOP;
  RETURN lpad(out, n, '0');
END
$fn$;

CREATE OR REPLACE FUNCTION mes_applications.crc32(donnees bytea) RETURNS bigint
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $fn$
DECLARE
  crc bigint := 4294967295; i integer; k integer;
BEGIN
  FOR i IN 0 .. length(donnees) - 1 LOOP
    crc := crc # get_byte(donnees, i);
    FOR k IN 1 .. 8 LOOP
      IF (crc & 1) = 1 THEN crc := (crc >> 1) # 3988292384; ELSE crc := crc >> 1; END IF;
    END LOOP;
  END LOOP;
  RETURN crc # 4294967295;
END
$fn$;

CREATE OR REPLACE FUNCTION mes_applications.jeton(hex text) RETURNS text
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $fn$
DECLARE
  n numeric := 0; i integer; corps text;
BEGIN
  IF hex !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'valeur de départ invalide'; END IF;
  FOR i IN 1 .. 64 LOOP
    n := n * 16 + ('x' || substr(hex, i, 1))::bit(4)::integer;
  END LOOP;
  corps := 'bok_' || mes_applications.base62(n, 43);
  RETURN corps || mes_applications.base62(mes_applications.crc32(convert_to(corps, 'UTF8'))::numeric, 6);
END
$fn$;

-- Les clés attendues : par compte lié à Authentik (sujet haché unique), l'empreinte sha256 du jeton entier, seule valeur que
-- BookOrbit garde (api_keys.token_hash). Un compte au sujet partagé n'a pas de clé.
DROP FUNCTION IF EXISTS mes_applications.eligibles(text);
CREATE FUNCTION mes_applications.eligibles(seed text)
RETURNS TABLE (user_id integer, token text, hash text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $fn$
  SELECT u.id, t.token, encode(sha256(convert_to(t.token, 'UTF8')), 'hex')
  FROM public.users u
  CROSS JOIN LATERAL (SELECT mes_applications.jeton(encode(sha256(convert_to(seed || ':bookorbit:' || u.oidc_subject, 'UTF8')), 'hex')) AS token) t
  WHERE u.oidc_subject ~ '^[0-9a-f]{64}$' AND rtrim(u.oidc_issuer, '/') = 'https://auth.smadja.dev/application/o/bookorbit'
    AND u.active
    AND NOT EXISTS (SELECT 1 FROM public.users o WHERE o.oidc_subject = u.oidc_subject AND o.id <> u.id)
$fn$;

CREATE OR REPLACE FUNCTION mes_applications.synchroniser(seed text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET lock_timeout = '10s' AS $fn$
DECLARE
  colonnes text; manque text; r record; neuve integer; echecs integer := 0;
BEGIN
  IF seed IS NULL OR length(seed) < 32 THEN
    RAISE EXCEPTION 'graine absente ou trop courte, rien n''est écrit';
  END IF;
  IF has_schema_privilege('bookorbit_assistant', 'public', 'CREATE') THEN
    RAISE EXCEPTION 'schéma public ouvert en écriture (restauration ?), rien n''est écrit : synchroniser bookorbit';
  END IF;
  SELECT string_agg(attname::text, ',' ORDER BY attname COLLATE "C") INTO colonnes
    FROM pg_attribute WHERE attrelid = to_regclass('public.api_keys') AND attnum > 0 AND NOT attisdropped;
  IF colonnes IS DISTINCT FROM 'access,admin,audience,created_at,created_by,expires_at,id,last_used_at,last_used_ip,library_limited,name,permissions,revoked_at,token_hash,token_hint,user_id' THEN
    RAISE EXCEPTION 'schéma de api_keys changé, rien n''est écrit : relire BookOrbit';
  END IF;
  SELECT string_agg(w.col, ', ') INTO manque FROM unnest(ARRAY['id', 'oidc_subject', 'oidc_issuer', 'active']) AS w(col)
  WHERE NOT EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = to_regclass('public.users') AND a.attname = w.col AND NOT a.attisdropped);
  IF manque IS NOT NULL THEN
    RAISE EXCEPTION 'schéma de users changé, rien n''est écrit : %', manque;
  END IF;
  IF to_regclass('public.user_permissions') IS NULL THEN
    RAISE EXCEPTION 'table user_permissions absente, rien n''est écrit : relire BookOrbit';
  END IF;
  -- Clés suivies encore intactes : retirées (compte délié ou désactivé), ou remplacées (graine changée, clé révoquée ou
  -- droits modifiés). Une clé supprimée par la personne n'est plus jamais touchée ni recréée.
  FOR r IN SELECT c.user_id, c.key_id, c.key_hash, e.hash
      FROM mes_applications.cle_assistant c
      JOIN public.api_keys k ON k.id = c.key_id AND k.user_id = c.user_id AND k.token_hash = c.key_hash
      LEFT JOIN mes_applications.eligibles(seed) e ON e.user_id = c.user_id
      WHERE e.hash IS NULL OR e.hash <> c.key_hash OR k.admin OR k.access <> 'write' OR k.library_limited
        OR k.revoked_at IS NOT NULL OR k.expires_at IS NOT NULL OR k.permissions <> '{}'::text[]
  LOOP
    DELETE FROM public.api_keys WHERE id = r.key_id AND token_hash = r.key_hash;
    CONTINUE WHEN NOT FOUND;
    DELETE FROM mes_applications.cle_assistant WHERE user_id = r.user_id;
  END LOOP;
  -- Comptes jamais inscrits, un par un : un échec n'arrête pas les autres. Le droit « api_keys » est posé sur le compte :
  -- sans lui, BookOrbit refuse toute clé de ce compte (api-key.authenticator.ts).
  FOR r IN SELECT e.user_id, e.token, e.hash FROM mes_applications.eligibles(seed) e
      WHERE NOT EXISTS (SELECT 1 FROM mes_applications.cle_assistant c WHERE c.user_id = e.user_id)
  LOOP
    BEGIN
      INSERT INTO public.user_permissions (user_id, permission_name) VALUES (r.user_id, 'api_keys') ON CONFLICT DO NOTHING;
      INSERT INTO public.api_keys (user_id, name, token_hash, token_hint, audience, access, permissions, admin, library_limited)
      VALUES (r.user_id, 'Assistant (Mes applications)', r.hash, right(r.token, 4), 'api', 'write', '{}'::text[], false, false)
      RETURNING id INTO neuve;
      INSERT INTO mes_applications.cle_assistant (user_id, key_id, key_hash) VALUES (r.user_id, neuve, r.hash);
    EXCEPTION WHEN OTHERS THEN
      echecs := echecs + 1;
      RAISE WARNING 'un compte non inscrit (SQLSTATE %)', SQLSTATE;
    END;
  END LOOP;
  RETURN echecs;
END
$fn$;

REVOKE ALL ON FUNCTION mes_applications.base62(numeric, integer), mes_applications.crc32(bytea), mes_applications.jeton(text),
  mes_applications.eligibles(text), mes_applications.synchroniser(text) FROM PUBLIC;
REVOKE ALL ON public.users, public.api_keys, public.user_permissions, mes_applications.cle_assistant FROM bookorbit_assistant;
REVOKE ALL ON SCHEMA mes_applications FROM PUBLIC;
GRANT CONNECT ON DATABASE bookorbit TO bookorbit_assistant;
GRANT USAGE ON SCHEMA mes_applications TO bookorbit_assistant;
GRANT EXECUTE ON FUNCTION mes_applications.synchroniser(text) TO bookorbit_assistant;
COMMIT;
