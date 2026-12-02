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
-- Runs with run_if = ALL_DONE: a failed run still costs money, so it is recorded too.
-- Idempotent PER RUN: MERGE on run_id -> a repaired run updates its own row
-- instead of adding a second one. A NEW run (new run_id) adds a new row.
-- =============================================================================

CREATE TABLE IF NOT EXISTS IDENTIFIER(:catalog_name || '.gold.finops_telemetry') (
  run_id              BIGINT    NOT NULL COMMENT 'Databricks job run id',
  job_id              BIGINT             COMMENT 'Databricks job id',
  target_env          STRING    NOT NULL COMMENT 'Bundle target (dev/prod)',
  domain              STRING    NOT NULL COMMENT 'Business domain that owns the pipeline',
  cost_center         STRING    NOT NULL COMMENT 'Cost center charged for the compute',
  run_started_at      TIMESTAMP          COMMENT 'Job run start time',
  recorded_at         TIMESTAMP          COMMENT 'When this row was written',
  duration_seconds    BIGINT             COMMENT 'Run start -> telemetry task',
  rows_processed      BIGINT             COMMENT 'Rows written across bronze+silver+gold',
  simulated_dbus      DOUBLE             COMMENT 'duration_h * dbu_per_hour',
  simulated_dbu_cost  DOUBLE             COMMENT 'simulated_dbus * usd_per_dbu (USD)'
)
COMMENT 'Simulated FinOps telemetry: one row per pipeline run.';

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
  )
  SELECT
    run_id, job_id,
    :env          AS target_env,
    :domain       AS domain,
    :cost_center  AS cost_center,
    run_started_at, recorded_at, duration_seconds, rows_processed,
    round(duration_seconds / 3600.0 * CAST(:dbu_per_hour AS DOUBLE), 6)                    AS simulated_dbus,
    round(duration_seconds / 3600.0 * CAST(:dbu_per_hour AS DOUBLE)
          * CAST(:usd_per_dbu AS DOUBLE), 6)                                               AS simulated_dbu_cost
  FROM run
) AS s
ON t.run_id = s.run_id
WHEN MATCHED THEN UPDATE SET *
WHEN NOT MATCHED THEN INSERT *;

EXECUTE IMMEDIATE format_string(
  'ALTER TABLE `%s`.gold.finops_telemetry SET TAGS (\'env\' = \'%s\', \'domain\' = \'%s\', \'cost_center\' = \'%s\', \'data_classification\' = \'internal\')',
  :catalog_name, :env, :domain, :cost_center);
