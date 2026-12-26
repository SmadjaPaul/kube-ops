-- Lignes d'essai dans la base du SERVICE, hors des tables de l'application. psql -v lot=A, puis -v lot=B apres la copie
-- de base : B n'existe que dans les WAL, sa presence dans la copie prouve leur rejeu.
\set ON_ERROR_STOP on
CREATE SCHEMA IF NOT EXISTS essai AUTHORIZATION vaultwarden;
SET ROLE vaultwarden;
CREATE TABLE IF NOT EXISTS essai.lot (lot text, n int, valeur text, PRIMARY KEY (lot, n));
INSERT INTO essai.lot SELECT :'lot', n, md5(random()::text) FROM generate_series(1, 500) n;
RESET ROLE;
SELECT pg_switch_wal();
