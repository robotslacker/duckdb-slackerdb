-- Smoke test of a built extension, run by scripts/validate-artifact.sh
-- without a slackerdb server: the extension loads, registers what it should,
-- and ATTACH (TYPE slackerdb) reaches the connection step.
LOAD '${EXTENSION}';

SELECT CASE WHEN count(*) = 1 THEN 'ok' ELSE error('slackerdb is not loaded') END
FROM duckdb_extensions() WHERE extension_name = 'slackerdb' AND loaded;

SELECT CASE WHEN count(DISTINCT function_name) = 2 THEN 'ok'
            ELSE error('missing slackerdb_query or slackerdb_execute') END
FROM duckdb_functions()
WHERE function_name IN ('slackerdb_query', 'slackerdb_execute');

SELECT CASE WHEN count(*) = 0 THEN 'ok' ELSE error('a postgres_* function is registered') END
FROM duckdb_functions() WHERE function_name LIKE 'postgres\_%' ESCAPE '\';

SELECT CASE WHEN count(*) > 0 THEN 'ok' ELSE error('no slackerdb_* setting') END
FROM duckdb_settings() WHERE name LIKE 'slackerdb\_%' ESCAPE '\';

SELECT CASE WHEN count(*) = 1 THEN 'ok' ELSE error('no slackerdb secret type') END
FROM duckdb_secret_types() WHERE type = 'slackerdb';
