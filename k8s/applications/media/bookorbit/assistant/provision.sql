\set ON_ERROR_STOP on
\getenv seed ASSISTANT_KEY_SEED
SET statement_timeout = '60s';
SELECT mes_applications.synchroniser($1) > 0 AS partiel \bind :seed \gset
\if :partiel
  DO $end$ BEGIN RAISE EXCEPTION 'des comptes sont en échec, les autres sont à jour'; END $end$;
\endif
