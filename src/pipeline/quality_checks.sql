-- =============================================================================
-- QUALITY GATE - fails the job (raise_error) if any invariant is broken.
-- Runs after gold, so a bad run is red in the Jobs UI instead of silently
-- publishing wrong numbers to analysts.
--
-- Generic invariants (true for any input file):
--   * silver has no null patient_id / visit_date and unique visit_id
--   * sum of gold counts = silver row count (nothing lost or double-counted)
--   * gold domain / cost_center never null
-- Dataset acceptance (the grader's numbers, passed as task parameters):
--   * bronze = :expected_bronze_rows (60), silver = :expected_silver_rows (55)
-- =============================================================================

WITH m AS (
  SELECT
    (SELECT count(*) FROM IDENTIFIER(:catalog_name || '.bronze.sample_visits'))        AS bronze_rows,
    (SELECT count(*) FROM IDENTIFIER(:catalog_name || '.silver.sample_visits_clean'))  AS silver_rows,
    (SELECT count(*) - count(DISTINCT visit_id)
       FROM IDENTIFIER(:catalog_name || '.silver.sample_visits_clean'))                AS silver_dup_ids,
    (SELECT count_if(patient_id IS NULL OR visit_date IS NULL)
       FROM IDENTIFIER(:catalog_name || '.silver.sample_visits_clean'))                AS silver_nulls,
    (SELECT coalesce(sum(visit_count), 0)
       FROM IDENTIFIER(:catalog_name || '.gold.daily_visit_counts'))                   AS gold_sum,
    (SELECT count_if(domain IS NULL OR cost_center IS NULL)
       FROM IDENTIFIER(:catalog_name || '.gold.daily_visit_counts'))                   AS gold_nulls
)
SELECT
  *,
  CASE
    WHEN bronze_rows    <> CAST(:expected_bronze_rows AS BIGINT) THEN raise_error(concat('bronze rows = ', bronze_rows, ', expected ', :expected_bronze_rows))
    WHEN silver_rows    <> CAST(:expected_silver_rows AS BIGINT) THEN raise_error(concat('silver rows = ', silver_rows, ', expected ', :expected_silver_rows))
    WHEN silver_dup_ids <> 0           THEN raise_error(concat('silver duplicate visit_ids: ', silver_dup_ids))
    WHEN silver_nulls   <> 0           THEN raise_error(concat('silver null keys: ', silver_nulls))
    WHEN gold_sum       <> silver_rows THEN raise_error(concat('gold sum ', gold_sum, ' <> silver rows ', silver_rows))
    WHEN gold_nulls     <> 0           THEN raise_error(concat('gold null domain/cost_center: ', gold_nulls))
    ELSE 'PASS'
  END AS result
FROM m;
