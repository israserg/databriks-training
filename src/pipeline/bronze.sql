-- =============================================================================
-- BRONZE - raw ingest. Exactly what arrived, nothing fixed.
--
-- * Every source column is kept as STRING (inferSchema => false): the invalid
--   date '2025-02-30', empty patient_ids and duplicates must survive untouched.
-- * _rescued_data: added by read_files; holds values that don't fit the schema.
-- * Audit columns: _ingested_at, _env, _domain (+ _source_file for lineage).
-- * Idempotent: CREATE OR REPLACE = full refresh, always 60 rows. The old
--   version stays in the Delta log (DESCRIBE HISTORY) until VACUUM.
-- =============================================================================

CREATE OR REPLACE TABLE IDENTIFIER(:catalog_name || '.bronze.sample_visits')
COMMENT 'Raw hospital visits exactly as received, plus audit columns. All source columns STRING.'
AS
SELECT
  *,
  current_timestamp()  AS _ingested_at,
  :env                 AS _env,
  :domain              AS _domain,
  _metadata.file_path  AS _source_file
FROM read_files(
  '/Volumes/' || :catalog_name || '/bronze/raw/sample_visits.csv',
  format      => 'csv',
  header      => true,
  inferSchema => false
);

-- Table tags (see apply_tags.sql for why EXECUTE IMMEDIATE).
EXECUTE IMMEDIATE format_string(
  'ALTER TABLE `%s`.bronze.sample_visits SET TAGS (\'env\' = \'%s\', \'domain\' = \'%s\', \'cost_center\' = \'%s\', \'data_classification\' = \'restricted\')',
  :catalog_name, :env, :domain, :cost_center);
