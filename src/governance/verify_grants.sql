-- =============================================================================
-- verify_grants.sql - proves the least-privilege model for ONE environment.
--
-- Output: one row per rule with expected vs actual and PASS/FAIL,
--         plus a final OVERALL row. Every row must say PASS.
--
-- Parameters (SQL editor shows them as input boxes; a job task passes them):
--   :catalog_name    sheba_sandbox_dev | sheba_sandbox_prod
--   :env             dev | prod
--   :engineer_group  data_engineers
--   :analyst_group   data_analysts
--
-- Source: system.information_schema (Unity Catalog metadata, like pg_catalog).
--   * schema/table privilege views include INHERITED rows
--     (inherited_from = 'CATALOG' / 'SCHEMA'), so these checks cover
--     EFFECTIVE privileges, not just direct GRANTs.
--   * Rows are only visible for objects the caller can see -> run as the
--     catalog owner or a workspace admin.
--   * Object OWNERS hold implicit privileges that are not listed as grants;
--     ownership is the deploying identity by design.
-- =============================================================================

WITH params AS (
  SELECT :catalog_name   AS cat,
         :env            AS env,
         :engineer_group AS eng,
         :analyst_group  AS ana
),

-- Effective privileges at each level, limited to this catalog.
cat_priv AS (
  SELECT cp.grantee, cp.privilege_type
  FROM system.information_schema.catalog_privileges cp
  JOIN params p ON cp.catalog_name = p.cat
),
sch_priv AS (
  SELECT sp.grantee, sp.schema_name, sp.privilege_type
  FROM system.information_schema.schema_privileges sp
  JOIN params p ON sp.catalog_name = p.cat
  -- information_schema is system-managed: `account users` always has
  -- USE_SCHEMA on it (metadata only, filtered to what each user may see).
  WHERE sp.schema_name <> 'information_schema'
),
tbl_priv AS (
  SELECT tp.grantee, tp.table_schema, tp.table_name, tp.privilege_type
  FROM system.information_schema.table_privileges tp
  JOIN params p ON tp.table_catalog = p.cat
  -- Same system grant at table level: `account users` SELECT on the
  -- information_schema views.
  WHERE tp.table_schema <> 'information_schema'
),

-- Privileges that change data or structure (anything beyond read).
write_privs AS (
  SELECT explode(array(
    'MODIFY', 'CREATE_TABLE', 'CREATE_VIEW', 'CREATE_MATERIALIZED_VIEW',
    'CREATE_FUNCTION', 'CREATE_VOLUME', 'WRITE_VOLUME', 'CREATE_SCHEMA',
    'ALL_PRIVILEGES', 'MANAGE', 'APPLY_TAG')) AS privilege_type
),

checks AS (
  -- ---------------------------------------------------------------- structure
  SELECT 1 AS check_no,
         'Medallion schemas exist (bronze, silver, gold); no unmanaged schemas' AS rule,
         'bronze, gold, silver' AS expected,
         (SELECT array_join(array_sort(collect_set(s.schema_name)), ', ')
            FROM system.information_schema.schemata s JOIN params p ON s.catalog_name = p.cat
           WHERE s.schema_name <> 'information_schema') AS actual

  -- ----------------------------------------------------------------- analysts
  UNION ALL
  SELECT 2, 'Analysts: catalog level = USE_CATALOG only (nothing that inherits)',
         'USE_CATALOG',
         (SELECT array_join(array_sort(collect_set(c.privilege_type)), ', ')
            FROM cat_priv c JOIN params p ON c.grantee = p.ana)

  UNION ALL
  SELECT 3, 'Analysts: gold = USE_SCHEMA + SELECT (read-only)',
         'SELECT, USE_SCHEMA',
         (SELECT array_join(array_sort(collect_set(s.privilege_type)), ', ')
            FROM sch_priv s JOIN params p ON s.grantee = p.ana
           WHERE s.schema_name = 'gold')

  UNION ALL
  SELECT 4, 'Analysts: NO privileges on bronze (raw data)',
         '(none)',
         coalesce(nullif((SELECT array_join(array_sort(collect_set(s.privilege_type)), ', ')
            FROM sch_priv s JOIN params p ON s.grantee = p.ana
           WHERE s.schema_name = 'bronze'), ''), '(none)')

  UNION ALL
  SELECT 5, 'Analysts: NO privileges on silver',
         '(none)',
         coalesce(nullif((SELECT array_join(array_sort(collect_set(s.privilege_type)), ', ')
            FROM sch_priv s JOIN params p ON s.grantee = p.ana
           WHERE s.schema_name = 'silver'), ''), '(none)')

  UNION ALL
  SELECT 6, 'Analysts: no direct table grants in bronze/silver',
         '0',
         CAST((SELECT count(*) FROM tbl_priv t JOIN params p ON t.grantee = p.ana
                WHERE t.table_schema IN ('bronze', 'silver')) AS STRING)

  UNION ALL
  SELECT 7, 'Analysts: no write privilege anywhere (catalog/schema/table)',
         '0',
         CAST((SELECT count(*) FROM (
                 SELECT grantee, privilege_type FROM cat_priv
                 UNION ALL SELECT grantee, privilege_type FROM sch_priv
                 UNION ALL SELECT grantee, privilege_type FROM tbl_priv) x
               JOIN params p ON x.grantee = p.ana
               JOIN write_privs w USING (privilege_type)) AS STRING)

  -- ---------------------------------------------------------------- engineers
  UNION ALL
  SELECT 8, 'Engineers: can read every medallion schema (USE_SCHEMA + SELECT)',
         '3',
         CAST((SELECT count(*) FROM (
                 SELECT s.schema_name
                   FROM sch_priv s JOIN params p ON s.grantee = p.eng
                  WHERE s.schema_name IN ('bronze', 'silver', 'gold')
                    AND s.privilege_type IN ('USE_SCHEMA', 'SELECT')
                  GROUP BY s.schema_name
                 HAVING count(DISTINCT s.privilege_type) = 2)) AS STRING)

  UNION ALL
  SELECT 9, 'Engineers: write (MODIFY, CREATE_TABLE) only in dev; none in prod',
         (SELECT CASE WHEN env = 'dev' THEN 'CREATE_TABLE, MODIFY' ELSE '(none)' END FROM params),
         coalesce(nullif((SELECT array_join(array_sort(collect_set(c.privilege_type)), ', ')
            FROM cat_priv c JOIN params p ON c.grantee = p.eng
           WHERE c.privilege_type IN ('MODIFY', 'CREATE_TABLE')), ''), '(none)')

  -- --------------------------------------------------------------- principals
  UNION ALL
  SELECT 10, 'Only the two managed groups hold privileges (no broad groups/users)',
         '(none)',
         coalesce(nullif((SELECT array_join(array_sort(collect_set(x.grantee)), ', ')
            FROM (SELECT grantee FROM cat_priv
                  UNION ALL SELECT grantee FROM sch_priv
                  UNION ALL SELECT grantee FROM tbl_priv) x
            JOIN params p ON x.grantee NOT IN (p.eng, p.ana)), ''), '(none)')
)

SELECT check_no,
       rule,
       expected,
       coalesce(actual, '(none)') AS actual,
       CASE WHEN expected = coalesce(actual, '(none)') THEN 'PASS' ELSE 'FAIL' END AS result
FROM checks

UNION ALL

SELECT 99,
       concat('OVERALL for ', (SELECT cat FROM params)),
       'all PASS',
       concat(CAST(sum(CASE WHEN expected = coalesce(actual, '(none)') THEN 1 ELSE 0 END) AS STRING),
              '/', CAST(count(*) AS STRING), ' PASS'),
       CASE WHEN min(CASE WHEN expected = coalesce(actual, '(none)') THEN 1 ELSE 0 END) = 1
            THEN 'PASS' ELSE 'FAIL' END
FROM checks

ORDER BY check_no;
