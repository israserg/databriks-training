-- =============================================================================
-- apply_tags.sql - Unity Catalog tags on the catalog and the medallion schemas.
-- (Table tags are applied by each layer's SQL right after the table is built.)
--
-- Why a SQL task: bundle catalog/schema resources have no `tags` field, so this
-- is the "not expressible as a bundle resource" part of the setup.
-- Idempotent: SET TAGS overwrites the same keys with the same values.
--
-- Why EXECUTE IMMEDIATE: ALTER ... SET TAGS accepts neither IDENTIFIER(:param)
-- nor parameter markers as values, so the statement is composed as a string
-- (like PL/pgSQL `EXECUTE format(...)`). Values come from bundle variables,
-- never from end users.
--
-- data_classification scheme: public < internal < confidential < restricted
--   bronze, silver : restricted  (patient-level records incl. patient_id = PHI)
--   gold           : internal    (aggregated counts, no patient identifiers)
--   catalog        : restricted  (= highest classification it contains)
-- =============================================================================

DECLARE OR REPLACE VARIABLE base_tags STRING DEFAULT format_string(
  '\'env\' = \'%s\', \'domain\' = \'%s\', \'cost_center\' = \'%s\'',
  :env, :domain, :cost_center);

EXECUTE IMMEDIATE format_string(
  'ALTER CATALOG `%s` SET TAGS (%s, \'data_classification\' = \'restricted\')',
  :catalog_name, base_tags);

EXECUTE IMMEDIATE format_string(
  'ALTER SCHEMA `%s`.bronze SET TAGS (%s, \'data_classification\' = \'restricted\')',
  :catalog_name, base_tags);

EXECUTE IMMEDIATE format_string(
  'ALTER SCHEMA `%s`.silver SET TAGS (%s, \'data_classification\' = \'restricted\')',
  :catalog_name, base_tags);

EXECUTE IMMEDIATE format_string(
  'ALTER SCHEMA `%s`.gold SET TAGS (%s, \'data_classification\' = \'internal\')',
  :catalog_name, base_tags);
