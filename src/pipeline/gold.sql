-- =============================================================================
-- GOLD - analyst-ready daily visit counts by department and visit_date.
--
-- domain / cost_center come from the source rows (which cost center the visit
-- belongs to). coalesce() falls back to the bundle variables so they can never
-- be NULL in gold, even if a future file omits them.
--
-- No patient identifiers here -> data_classification = internal, and this is
-- the only schema analysts can read.
-- Idempotent: full refresh from silver. sum(visit_count) = silver row count.
-- =============================================================================

CREATE OR REPLACE TABLE IDENTIFIER(:catalog_name || '.gold.daily_visit_counts')
COMMENT 'Daily visit counts by department and visit date. Analyst-facing.'
AS
SELECT
  visit_date,
  department,
  coalesce(domain, :domain)            AS domain,
  coalesce(cost_center, :cost_center)  AS cost_center,
  count(*)                             AS visit_count,
  current_timestamp()                  AS _refreshed_at
FROM IDENTIFIER(:catalog_name || '.silver.sample_visits_clean')
GROUP BY 1, 2, 3, 4;

EXECUTE IMMEDIATE format_string(
  'ALTER TABLE `%s`.gold.daily_visit_counts SET TAGS (\'env\' = \'%s\', \'domain\' = \'%s\', \'cost_center\' = \'%s\', \'data_classification\' = \'internal\')',
  :catalog_name, :env, :domain, :cost_center);
