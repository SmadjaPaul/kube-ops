-- Empreinte de toutes les tables : nom, nombre de lignes, somme de controle. Aucune donnee affichee.
-- Joue a l'identique sur le service et sur la copie ; les deux sorties doivent etre egales.
\set ON_ERROR_STOP on
SET timezone = 'UTC';
\pset format unaligned
\pset tuples_only on
SELECT format(
  'SELECT %L, count(*), md5(coalesce(string_agg(md5(t::text), '''' ORDER BY md5(t::text)), '''')) FROM %I.%I t',
  schemaname || '.' || tablename, schemaname, tablename)
FROM pg_tables WHERE schemaname IN ('public', 'essai') ORDER BY schemaname, tablename
\gexec
