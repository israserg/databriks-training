-- =============================================================================
-- FINOPS TELEMETRY - one row per job run in gold.finops_telemetry.
--
-- Free Edition has no system.billing.usage / list_prices, so cost is SIMULATED
-- the same way real billing works (compute time x size -> DBUs -> x price):
--
--   duration_seconds   = now - job start            ({{job.start_time}} dynamic value)
--   simulated_dbus     = duration_seconds / 3600 * :dbu_per_hour
--   simulated_dbu_cost = simulated_dbus * :usd_per_dbu          (USD)
--
--   dbu_per_hour = 4    ~ 2X-Small serverless SQL warehouse   (assumption)
--   usd_per_dbu  = 0.70 ~ serverless SQL list price           (assumption)
--   rows_processed     = rows written by this run across bronze + silver + gold
--
-- Money is DECIMAL (exact), never DOUBLE: binary floats can't represent most
-- decimal fractions, so sums drift (0.032668 + 0.039668 = 0.07233600000000001).
--
-- Runs with run_if = ALL_DONE: a failed run still costs money, so it is recorded too.
-- Idempotent PER RUN: MERGE on run_id -> a repaired run updates its own row
-- instead of adding a second one. A NEW run (new run_id) adds a new row.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Schema migration v1 -> v2: DOUBLE -> DECIMAL(12,6) for the two money/DBU
--    columns. Delta can't change DOUBLE to DECIMAL in place, and a Replace-Table-
--    As-Select can't declare a schema, so: rename -> create -> copy -> drop.
--    Idempotent; keeps history; a no-op on fresh catalogs and on every later run.
--    Step 3 keys on the BACKUP table existing (not the column type), so a run
--    that died halfway is completed by the next run instead of stranding data.
--    Session variables + EXECUTE IMMEDIATE = conditional DDL in a SQL file task.
-- -----------------------------------------------------------------------------
DECLARE OR REPLACE VARIABLE noop STRING DEFAULT 'SELECT 1';

DECLARE OR REPLACE VARIABLE cost_type STRING;
SET VARIABLE cost_type = (
  SELECT max(data_type) FROM system.information_schema.columns
  WHERE table_catalog = :catalog_name AND table_schema = 'gold'
    AND table_name = 'finops_telemetry' AND column_name = 'simulated_dbu_cost');

-- 1a. v1 table found -> move it aside
EXECUTE IMMEDIATE IF(cost_type = 'DOUBLE',
  format_string('ALTER TABLE `%s`.gold.finops_telemetry RENAME TO `%s`.gold.finops_telemetry_v1_double',
                :catalog_name, :catalog_name),
  noop);

-- -----------------------------------------------------------------------------
-- 2. Current schema (v2) - the single definition of the table.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS IDENTIFIER(:catalog_name || '.gold.finops_telemetry') (
  run_id              BIGINT         NOT NULL COMMENT 'Databricks job run id',
  job_id              BIGINT                  COMMENT 'Databricks job id',
  target_env          STRING         NOT NULL COMMENT 'Bundle target (dev/prod)',
  domain              STRING         NOT NULL COMMENT 'Business domain that owns the pipeline',
  cost_center         STRING         NOT NULL COMMENT 'Cost center charged for the compute',
  run_started_at      TIMESTAMP               COMMENT 'Job run start time',
  recorded_at         TIMESTAMP               COMMENT 'When this row was written',
  duration_seconds    BIGINT                  COMMENT 'Run start -> telemetry task',
  rows_processed      BIGINT                  COMMENT 'Rows written across bronze+silver+gold',
  simulated_dbus      DECIMAL(12,6)           COMMENT 'duration_h * dbu_per_hour',
  simulated_dbu_cost  DECIMAL(12,6)           COMMENT 'simulated_dbus * usd_per_dbu (USD)'
)
COMMENT 'Simulated FinOps telemetry: one row per pipeline run.';

-- 1b/1c. v1 backup exists -> copy its rows in (MERGE: safe to retry), then drop it
DECLARE OR REPLACE VARIABLE has_v1_backup BOOLEAN;
SET VARIABLE has_v1_backup = (
  SELECT count(*) > 0 FROM system.information_schema.tables
  WHERE table_catalog = :catalog_name AND table_schema = 'gold'
    AND table_name = 'finops_telemetry_v1_double');

EXECUTE IMMEDIATE IF(has_v1_backup,
  format_string(
    'MERGE INTO `%s`.gold.finops_telemetry AS t
     USING (SELECT * EXCEPT (simulated_dbus, simulated_dbu_cost),
                   CAST(simulated_dbus     AS DECIMAL(12,6)) AS simulated_dbus,
                   CAST(simulated_dbu_cost AS DECIMAL(12,6)) AS simulated_dbu_cost
            FROM `%s`.gold.finops_telemetry_v1_double) AS s
     ON t.run_id = s.run_id
     WHEN NOT MATCHED THEN INSERT *',
    :catalog_name, :catalog_name),
  noop);

EXECUTE IMMEDIATE IF(has_v1_backup,
  format_string('DROP TABLE `%s`.gold.finops_telemetry_v1_double', :catalog_name),
  noop);

-- -----------------------------------------------------------------------------
-- 3. Record this run.
-- -----------------------------------------------------------------------------
MERGE INTO IDENTIFIER(:catalog_name || '.gold.finops_telemetry') AS t
USING (
  WITH run AS (
    SELECT
      CAST(:run_id AS BIGINT)                                         AS run_id,
      CAST(:job_id AS BIGINT)                                         AS job_id,
      timestamp_millis(CAST(:job_start_ms AS BIGINT))                 AS run_started_at,
      current_timestamp()                                             AS recorded_at,
      CAST((unix_millis(current_timestamp())
            - CAST(:job_start_ms AS BIGINT)) / 1000 AS BIGINT)        AS duration_seconds,
      (SELECT count(*) FROM IDENTIFIER(:catalog_name || '.bronze.sample_visits'))
      + (SELECT count(*) FROM IDENTIFIER(:catalog_name || '.silver.sample_visits_clean'))
      + (SELECT count(*) FROM IDENTIFIER(:catalog_name || '.gold.daily_visit_counts'))
                                                                      AS rows_processed
  ),
  priced AS (
    -- Decimal arithmetic, MULTIPLY FIRST, DIVIDE LAST: a decimal division keeps
    -- only ~6 fractional digits, so dividing early (duration / 3600) rounds an
    -- intermediate value and the error grows with each later multiplication.
    SELECT *,
      CAST(duration_seconds AS DECIMAL(18,0))
        * CAST(:dbu_per_hour AS DECIMAL(10,4))                        AS dbu_seconds,
      CAST(duration_seconds AS DECIMAL(18,0))
        * CAST(:dbu_per_hour AS DECIMAL(10,4))
        * CAST(:usd_per_dbu  AS DECIMAL(10,4))                        AS usd_seconds
    FROM run
  )
  SELECT
    run_id, job_id,
    :env          AS target_env,
    :domain       AS domain,
    :cost_center  AS cost_center,
    run_started_at, recorded_at, duration_seconds, rows_processed,
    CAST(dbu_seconds / 3600 AS DECIMAL(12,6))   AS simulated_dbus,      -- single rounding
    CAST(usd_seconds / 3600 AS DECIMAL(12,6))   AS simulated_dbu_cost   -- single rounding
  FROM priced
) AS s
ON t.run_id = s.run_id
WHEN MATCHED THEN UPDATE SET *
WHEN NOT MATCHED THEN INSERT *;

EXECUTE IMMEDIATE format_string(
  'ALTER TABLE `%s`.gold.finops_telemetry SET TAGS (\'env\' = \'%s\', \'domain\' = \'%s\', \'cost_center\' = \'%s\', \'data_classification\' = \'internal\')',
  :catalog_name, :env, :domain, :cost_center);
