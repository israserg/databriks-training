-- =============================================================================
-- SILVER - clean, standardized, validated, de-duplicated. One row per visit.
--
-- Quality rules (60 bronze rows -> 55 silver rows):
--   R1  drop rows with null/empty patient_id                    (-2: V051, V052)
--   R2  drop rows whose visit_date is not a real calendar date   (-1: V050 2025-02-30)
--   R3  drop duplicate records: identical in every business
--       column, differing only in visit_id                       (-2: V059=V013, V060=V027)
--   R4  enforce unique visit_id                                  (-0 in this file, kept as a guard)
--
-- NOTE on R3: the spec says "remove duplicate visit_id", but every visit_id in the
-- file is unique. The 2 duplicates are the same visit re-sent under a new ID, so
-- de-duplicating on visit_id alone would leave 57 rows. V002/V047 share patient,
-- department and date but differ in status -> NOT duplicates, both kept.
--
-- Idempotent: full refresh from bronze.
-- =============================================================================

CREATE OR REPLACE TABLE IDENTIFIER(:catalog_name || '.silver.sample_visits_clean')
COMMENT 'Cleaned hospital visits: typed, standardized, validated, de-duplicated.'
AS
WITH standardized AS (
  SELECT
    upper(trim(visit_id))                        AS visit_id,
    nullif(upper(trim(patient_id)), '')          AS patient_id,
    initcap(trim(department))                    AS department,
    try_to_date(trim(visit_date), 'yyyy-MM-dd')  AS visit_date,   -- invalid date -> NULL
    initcap(trim(status))                        AS status,
    lower(trim(domain))                          AS domain,
    upper(trim(cost_center))                     AS cost_center,
    _ingested_at
  FROM IDENTIFIER(:catalog_name || '.bronze.sample_visits')
),
valid AS (
  SELECT *
  FROM standardized
  WHERE patient_id IS NOT NULL   -- R1
    AND visit_date IS NOT NULL   -- R2
),
dedup_records AS (               -- R3: keep the first visit_id of each identical record
  SELECT *
  FROM valid
  QUALIFY row_number() OVER (
    PARTITION BY patient_id, department, visit_date, status, domain, cost_center
    ORDER BY visit_id) = 1
)
SELECT
  *,
  current_timestamp() AS _processed_at
FROM dedup_records
QUALIFY row_number() OVER (PARTITION BY visit_id ORDER BY _ingested_at) = 1;   -- R4

EXECUTE IMMEDIATE format_string(
  'ALTER TABLE `%s`.silver.sample_visits_clean SET TAGS (\'env\' = \'%s\', \'domain\' = \'%s\', \'cost_center\' = \'%s\', \'data_classification\' = \'restricted\')',
  :catalog_name, :env, :domain, :cost_center);
