#!/usr/bin/env python3
"""Pre-deploy bootstrap for Unity Catalog objects the bundle cannot create itself.

Why this exists:
  On Databricks Free Edition the metastore has no storage root ("Default Storage").
  The catalogs REST API used by bundle `resources.catalogs` then fails with
  "Metastore storage root URL does not exist", while SQL `CREATE CATALOG`
  works and places the catalog in Default Storage.

What it does (idempotent - safe on every deploy):
  1. CREATE CATALOG IF NOT EXISTS <catalog>
  2. DROP SCHEMA IF EXISTS <catalog>.default (auto-created, not bundle-managed)
  3. Converge catalog-level grants to exactly what the config says:
     REVOKE ALL from each managed group, then GRANT the configured set.
     (A plain GRANT never removes privileges, so config and reality would drift.)

Runs via `experimental.scripts.predeploy` in databricks.yml, i.e. before the
bundle creates the schemas that live inside this catalog. Auth: the hook does NOT
inherit `bundle deploy --profile X`, so the profile is passed in explicitly
(--profile "${workspace.profile}"); it is empty in CI, where the CLI reads the
DATABRICKS_* env vars. No secrets here. Standard library only.
"""

import argparse
import json
import subprocess
import sys
import time


PROFILE = ""  # set from --profile; empty = let the CLI use env vars / default


def api(method: str, path: str, body: dict | None = None) -> dict:
    """Call a Databricks REST endpoint through the CLI (reuses CLI auth)."""
    cmd = ["databricks", "api", method, path, "-o", "json"]
    if PROFILE:
        cmd += ["--profile", PROFILE]
    if body is not None:
        cmd += ["--json", json.dumps(body)]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        sys.exit(f"API call failed: {method} {path}\n{res.stderr.strip()}")
    return json.loads(res.stdout or "{}")


def run_sql(warehouse_id: str, statement: str) -> None:
    """Execute one SQL statement on the warehouse and wait for it to finish."""
    print(f"  SQL> {statement}")
    resp = api("post", "/api/2.0/sql/statements", {
        "warehouse_id": warehouse_id,
        "statement": statement,
        "wait_timeout": "50s",       # max synchronous wait allowed by the API
        "on_wait_timeout": "CONTINUE",
    })
    # A cold serverless warehouse may need longer than 50s: poll until done.
    while resp["status"]["state"] in ("PENDING", "RUNNING"):
        time.sleep(3)
        resp = api("get", f"/api/2.0/sql/statements/{resp['statement_id']}")
    state = resp["status"]["state"]
    if state != "SUCCEEDED":
        err = resp["status"].get("error", {}).get("message", "unknown error")
        sys.exit(f"SQL failed ({state}): {err}")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--profile", default="",
                   help="CLI profile the bundle was invoked with (empty in CI)")
    p.add_argument("--warehouse-id", required=True)
    p.add_argument("--catalog", required=True)
    p.add_argument("--env", required=True)
    p.add_argument("--engineer-group", required=True)
    p.add_argument("--engineer-privileges", required=True,
                   help='SQL privilege list, e.g. "USE CATALOG, USE SCHEMA, SELECT"')
    p.add_argument("--analyst-group", required=True)
    a = p.parse_args()

    global PROFILE
    PROFILE = a.profile

    cat = f"`{a.catalog}`"
    print(f"[uc_bootstrap] catalog={a.catalog} env={a.env}")

    run_sql(a.warehouse_id,
            f"CREATE CATALOG IF NOT EXISTS {cat} "
            f"COMMENT 'Sheba sandbox ({a.env}) - managed by bundle shebabricks'")

    # SQL CREATE CATALOG auto-creates a `default` schema. It is not part of the
    # bundle (ungoverned, untagged), so remove it. No CASCADE: if someone put a
    # table in it, this fails loudly instead of deleting data.
    run_sql(a.warehouse_id, f"DROP SCHEMA IF EXISTS {cat}.`default`")

    grants = {
        a.engineer_group: a.engineer_privileges,
        # Analysts may only ENTER the catalog; schema access is granted on gold only.
        a.analyst_group: "USE CATALOG",
    }
    for group, privileges in grants.items():
        run_sql(a.warehouse_id, f"REVOKE ALL PRIVILEGES ON CATALOG {cat} FROM `{group}`")
        run_sql(a.warehouse_id, f"GRANT {privileges} ON CATALOG {cat} TO `{group}`")

    print("[uc_bootstrap] done")


if __name__ == "__main__":
    main()
