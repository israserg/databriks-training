# shebabricks-dab-template

A Declarative Automation Bundle that builds a governed medallion pipeline on Databricks Free Edition:
Unity Catalog setup and grants, a serverless job, FinOps telemetry, an AI/BI dashboard and GitHub Actions CI/CD.

- [Setup](#setup-fresh-free-edition-workspace)
- [Manual preconditions](#manual-preconditions)
- [Architecture](#architecture)
- [Permission model](#permission-model)
- [Tagging strategy](#tagging-strategy)
- [FinOps telemetry](#finops-telemetry)
- [CI/CD](#cicd)
- [Limitations](#free-edition-limitations-and-design-trade-offs)

## Manual preconditions

These are the only steps that are not code.

| # | Step | Needed for |
| --- | --- | --- |
| 1 | Create groups `data_engineers` and `data_analysts`: **Settings → Identity and access → Groups → Manage → Add group** | every deploy (grants fail without them) |
| 2 | Keep the default SQL warehouse name, `Serverless Starter Warehouse` (the bundle looks it up by name) | every deploy |
| 3 | Install Databricks CLI **≥ 0.287** and `python3` (macOS, Linux or WSL) | local deploy |
| 4 | Create a service principal and GitHub secrets ([details](#cicd)) | CI/CD only |

Unity Catalog grants work with **account-level** groups only, which is what the UI path above creates.
Group creation was not restricted in my workspace, so the fallback path of the assignment was not needed.

## Setup (fresh Free Edition workspace)

```bash
git clone <repo-url> && cd <repo>
databricks auth login --host https://<your-workspace>.cloud.databricks.com --profile sheba

databricks bundle deploy -t dev --profile sheba
databricks bundle run medallion -t dev --profile sheba
```

The first deploy creates the catalog `sheba_sandbox_dev` and everything in it. No ids, hosts or paths need editing.

### Check the result

```sql
SELECT COUNT(*) FROM sheba_sandbox_dev.bronze.sample_visits;               -- 60
SELECT COUNT(*) FROM sheba_sandbox_dev.silver.sample_visits_clean;         -- 55
SELECT SUM(visit_count) FROM sheba_sandbox_dev.gold.daily_visit_counts;    -- 55
SELECT * FROM sheba_sandbox_dev.gold.finops_telemetry;                     -- one row per run
```

- **Grants:** paste [`src/governance/verify_grants.sql`](src/governance/verify_grants.sql) into the SQL editor and set
  `catalog_name=sheba_sandbox_dev`, `env=dev`, `engineer_group=data_engineers`, `analyst_group=data_analysts`.
  Expected: 10 checks and the `OVERALL` row all `PASS`.
- **Dashboard:** `[dev] Sheba FinOps` (pages *Sheba FinOps* and *Visits*).
- **Idempotency:** run the job again. The counts stay 60 / 55 / 55 and telemetry gains one row.

### One deployer per target

Deployment state is stored in the deployer's own workspace folder. Deploy a target either from your machine **or**
from CI, not both: a second identity has an empty state and fails on objects that already exist. To switch:

```bash
databricks bundle destroy -t dev --profile sheba
# then, in the SQL editor, as the catalog owner:  DROP CATALOG sheba_sandbox_dev CASCADE;
```

## Architecture

```mermaid
flowchart LR
  subgraph deploy["bundle deploy"]
    boot["predeploy hook<br/>catalog + catalog grants"] --> res["schemas, volume,<br/>job, dashboard"]
  end
  subgraph job["job: medallion (serverless)"]
    tags[apply_tags] --> land[land_raw] --> bz[bronze] --> sv[silver] --> gd[gold] --> qc[quality_checks] --> fin[finops_telemetry]
  end
  res --> job
  fin --> dash["AI/BI dashboard"]
```

| Path | Content |
| --- | --- |
| `databricks.yml` | variables, the `dev` and `prod` targets, the predeploy hook, CLI version pin |
| `resources/` | schemas, grants and volume; the job; the dashboard |
| `scripts/uc_bootstrap.py` | creates the catalog and converges catalog-level grants |
| `src/pipeline/` | landing, bronze, silver, gold, quality gate |
| `src/governance/` | tags and grant verification |
| `src/finops/` | telemetry |
| `src/data/sample_visits.csv` | the provided file, byte for byte |

### Targets

| Variable | dev | prod |
| --- | --- | --- |
| `catalog_name` | `sheba_sandbox_dev` | `sheba_sandbox_prod` |
| `cost_center` | `CC-200` | `CC-100` |
| `dbu_per_hour` | `8` | `4` |
| engineer privileges | read and write | read only |

`domain` (`clinical_operations`), `engineer_group`, `analyst_group`, `usd_per_dbu` and the quality-gate counts are
the same in both. The dev values for `cost_center` and `dbu_per_hour` simulate a chargeback change, to show on the
dashboard how a configuration change moves spend.

### Pipeline

| Layer | Table | Rule |
| --- | --- | --- |
| bronze | `bronze.sample_visits` | the file as received, all strings, plus `_ingested_at`, `_env`, `_domain`, `_source_file` |
| silver | `silver.sample_visits_clean` | typed and standardised; see the rules below |
| gold | `gold.daily_visit_counts` | visits by `visit_date`, `department`, `domain`, `cost_center` |

Silver drops 5 of the 60 rows:

- 2 with an empty `patient_id` (V051, V052).
- 1 with an impossible date, `2025-02-30` (V050).
- 2 duplicates: V059 repeats V013 and V060 repeats V027. **All `visit_id` values in the file are unique**; each
  duplicate is the same visit under a new id. De-duplicating on `visit_id` alone would leave 57 rows, so silver
  compares every business column first and keeps a `visit_id` uniqueness rule as a guard.

Every layer is a full refresh (`CREATE OR REPLACE`), which makes re-runs idempotent. `quality_checks` fails the job
if the counts differ from `expected_bronze_rows` / `expected_silver_rows`, if silver has null keys or repeated ids,
or if gold does not add up to silver. A change to the source data must update those two variables in the same
pull request.

## Permission model

| Principal | catalog | bronze (incl. raw files) | silver | gold |
| --- | --- | --- | --- | --- |
| `data_engineers`, dev | use | read, write | read, write | read, write |
| `data_engineers`, prod | use | read | read | read |
| `data_analysts` | `USE CATALOG` only | none | none | `USE SCHEMA`, `SELECT` |

- Engineers are granted at **catalog** level, so new schemas and tables inherit the privileges.
- Analysts are granted at **schema** level on gold, so nothing is inherited into bronze or silver.
- **Prod writes happen only through the deployed job**, which runs as the deploying identity. People read prod to
  debug and change it through a pull request. The default privilege set is the read-only one, and dev widens it.
- The predeploy hook runs `REVOKE ALL` then `GRANT` for both groups, so a privilege added by hand at catalog level
  is removed on the next deploy.
- Object owners and workspace admins have access that does not come from these grants. `verify_grants.sql` checks
  granted privileges.
- Analysts may run the dashboard (`CAN_RUN`). It is published with embedded credentials, and everything it reads is
  in gold, which analysts can also query directly.

## Tagging strategy

| Tag | Value | Purpose |
| --- | --- | --- |
| `env` | `dev` / `prod` | separate environments in searches and reports |
| `domain` | `clinical_operations` | data ownership |
| `cost_center` | per target | who pays for the pipeline |
| `data_classification` | see below | handling rules |

| Object | `data_classification` | Reason |
| --- | --- | --- |
| catalog | `restricted` | the highest level it contains |
| bronze, silver (schema and tables) | `restricted` | patient-level rows with `patient_id` |
| gold (schema and tables) | `internal` | aggregates and telemetry, no patient identifiers |

Catalog and schema tags are applied by `apply_tags.sql`, table tags by the SQL that builds each table, because
bundle catalog and schema resources have no `tags` field. The job carries `env`, `domain` and `cost_center` tags too.

Two different cost centers appear on purpose. In `gold.daily_visit_counts` it comes from the source rows (which
unit the visit belongs to). On tags and telemetry it comes from the bundle (which unit pays for the compute).

## FinOps telemetry

`gold.finops_telemetry` gets one row per job run, including failed runs (`run_if: ALL_DONE`). A repaired run updates
its own row (`MERGE` on `run_id`).

```text
duration_seconds   = telemetry task time - job start
simulated_dbus     = duration_seconds * dbu_per_hour / 3600
simulated_dbu_cost = duration_seconds * dbu_per_hour * usd_per_dbu / 3600      (USD, DECIMAL(12,6))
rows_processed     = rows in bronze + silver + gold daily_visit_counts
```

`usd_per_dbu` is `0.70`. Rates and prices are assumptions for the exercise, not a quote.

### Mapping to real billing (AWS + Databricks)

| Simulated here | Real source |
| --- | --- |
| `simulated_dbus` | `system.billing.usage.usage_quantity` |
| `usd_per_dbu` | `system.billing.list_prices`, by SKU and validity period |
| `run_id` | `usage_metadata.job_run_id` (and `job_id`) |
| `cost_center`, `domain`, `target_env` | `custom_tags` |

```sql
SELECT u.usage_date,
       u.custom_tags['cost_center']                           AS cost_center,
       u.custom_tags['domain']                                AS domain,
       SUM(u.usage_quantity)                                  AS dbus,
       SUM(u.usage_quantity * p.pricing.effective_list.default) AS list_cost_usd
FROM system.billing.usage u
JOIN system.billing.list_prices p
  ON  u.sku_name = p.sku_name
  AND u.cloud = p.cloud
  AND u.usage_start_time >= p.price_start_time
  AND (p.price_end_time IS NULL OR u.usage_start_time < p.price_end_time)
WHERE u.usage_unit = 'DBU'
GROUP BY ALL;
```

This query was not run: Free Edition has no billing system tables. It gives list price, not negotiated price.

How the tags would get there:

- **SQL warehouse (most of this job):** billed as one resource, so job tags do not split its cost. Use a tagged
  warehouse per domain or cost center, or estimate shares per query with `system.billing.attributed_cost`.
- **Serverless job tasks:** attributed by `job_id`; apply custom tags with serverless usage policies.
- **Classic compute:** cluster tags reach both `custom_tags` and the EC2 and EBS resources in your AWS account.
  Activate the same keys as **AWS cost allocation tags** to see them in Cost Explorer and the Cost and Usage Report.
- **Serverless compute:** runs outside your AWS account, so there are no EC2 resources to tag. Report it from
  `system.billing.usage`.
- **Storage and networking in your account** (S3 buckets, NAT): tag with the same keys in Terraform.

Unity Catalog tags describe data. They are not AWS tags and do not appear on the bill.

## CI/CD

[`.github/workflows/ci_cd.yml`](.github/workflows/ci_cd.yml)

| Trigger | What runs |
| --- | --- |
| pull request to `main` | `yamllint`, Python syntax check, `bundle validate --strict` for dev and prod |
| push to `main` | the checks, `bundle deploy -t dev`, `bundle run medallion -t dev` |
| manual (`workflow_dispatch`, `main` only) | the checks, `bundle deploy -t prod`. The job is not run |

### Set up for your own repository

1. **Runner:** the workflow uses my self-hosted label `arc-databricks`. Replace each `runs-on` value with
   `ubuntu-latest` (or your own runner label), otherwise jobs wait forever.
2. **Service principal:** **Settings → Identity and access → Service principals → Add**, then generate an OAuth
   secret on its **Secrets** tab.
3. **Add it to the `admins` group** (see the limitation below).
4. **Repository secrets** (Settings → Secrets and variables → Actions): `DATABRICKS_HOST`,
   `DATABRICKS_CLIENT_ID`, `DATABRICKS_CLIENT_SECRET`.
5. Optional: add required reviewers to the `prod` GitHub environment for an approval step.

If you already deployed dev from your machine, destroy it first ([one deployer per target](#one-deployer-per-target)).

## Free Edition limitations and design trade-offs

- **Catalogs cannot be bundle resources here.** The catalogs API fails with `Metastore storage root URL does not
  exist` (Default Storage), while SQL `CREATE CATALOG` works. The catalog and its grants are therefore created by an
  idempotent `predeploy` script. Schemas, volume, gold grants, job and dashboard are normal resources.
- **The CI service principal is a workspace admin**, because only admins can create catalogs on this metastore. In an
  enterprise, a metastore admin would grant it `CREATE CATALOG` only, or the platform team would create catalogs with
  Terraform.
- **One workspace for dev and prod.** Real setups separate workspaces per environment.
- **The quality gate runs after gold.** It detects a bad load but does not stop it from being visible. The next step
  would be write-audit-publish: build into staging tables, check, then publish.
- **Costs are simulated.** See [FinOps telemetry](#finops-telemetry).
- **Adding an environment** such as `staging` takes a new target with its own `env` and `catalog_name`, plus a
  workflow job. Check 9 in `verify_grants.sql` expects no write access for any `env` other than `dev`.
