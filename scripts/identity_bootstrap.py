#!/usr/bin/env python3
"""Create the ACCOUNT-LEVEL groups the bundle grants to (get-or-create, nothing else).

Why account-level:
  A Unity Catalog metastore belongs to the account, not to one workspace, and a
  GRANT resolves the principal name against ACCOUNT identities. A group created
  through the ordinary workspace SCIM API (/api/2.0/preview/scim/v2/Groups) is
  workspace-local: UC answers PRINCIPAL_DOES_NOT_EXIST. The account-level SCIM API
  is served from the workspace host too, so no account-console login is needed:
      /api/2.0/account/scim/v2/Groups

What it does (idempotent - safe to re-run, also in parallel):
  For every group name in config/identities.json:
    1. look it up by exact display name        (needs only the workspace-access entitlement)
    2. create it if missing                    (needs workspace admin - the lowest role that works)

What it deliberately does NOT do:
  - create anything that is not listed in the config (the config IS the allowlist)
  - delete or rename groups, or touch group membership
  - grant any privilege - grants stay in the bundle (resources/unity_catalog.yml and
    scripts/uc_bootstrap.py)

Identity: run it as the dedicated service principal "shebabricks-identity", never as a
person and never as the CI deploy principal. Auth is read by the CLI from
DATABRICKS_HOST / DATABRICKS_CLIENT_ID / DATABRICKS_CLIENT_SECRET (OAuth M2M), or pass
--profile when running locally. See README, "Identity bootstrap".

Standard library only (the CI runner has no pip).
"""

import argparse
import json
import re
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

SCIM_GROUPS = "/api/2.0/account/scim/v2/Groups"
SCIM_SCHEMA = "urn:ietf:params:scim:schemas:core:2.0:Group"

# Conservative names only: no spaces, quotes or wildcards, so a name can be placed in a
# SCIM filter without escaping, and a typo in the config cannot widen what gets created.
NAME_RE = re.compile(r"^[a-z][a-z0-9_]{2,62}$")
# Workspace built-ins; creating an account group with these names would only confuse grants.
RESERVED = {"admins", "users"}

DEFAULT_CONFIG = Path(__file__).resolve().parent.parent / "config" / "identities.json"
RETRY_SLEEP_SECONDS = 15

PROFILE = ""  # set from --profile; empty = the CLI reads the DATABRICKS_* env vars


class ApiError(Exception):
    """A failed CLI/API call; the message is the CLI's stderr."""


def api(method: str, path: str, body: dict | None = None) -> dict:
    """Call a Databricks REST endpoint through the CLI (reuses CLI auth)."""
    cmd = ["databricks", "api", method, path, "-o", "json"]
    if PROFILE:
        cmd += ["--profile", PROFILE]
    if body is not None:
        cmd += ["--json", json.dumps(body)]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        raise ApiError((res.stderr or res.stdout).strip())
    return json.loads(res.stdout or "{}")


def load_groups(config_path: Path) -> list[str]:
    """Read and validate the allowlist. Any problem aborts before any API call."""
    try:
        config = json.loads(config_path.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        sys.exit(f"Cannot read {config_path}: {exc}")
    groups = config.get("groups")
    if not isinstance(groups, list) or not groups:
        sys.exit(f"{config_path}: 'groups' must be a non-empty list")
    if len(set(groups)) != len(groups):
        sys.exit(f"{config_path}: duplicate group names")
    for name in groups:
        if not isinstance(name, str) or not NAME_RE.match(name):
            sys.exit(f"{config_path}: invalid group name {name!r} (allowed: {NAME_RE.pattern})")
        if name in RESERVED:
            sys.exit(f"{config_path}: {name!r} is a workspace built-in group, not creatable here")
    return groups


def find_group(name: str) -> str | None:
    """Return the id of the account-level group with this exact name, or None."""
    flt = urllib.parse.quote(f'displayName eq "{name}"')
    resp = api("get", f"{SCIM_GROUPS}?filter={flt}")
    for group in resp.get("Resources", []):
        if group.get("displayName") == name:
            return group["id"]
    return None


def create_group(name: str, wait_seconds: int) -> str:
    """Create the group. Retries PERMISSION_DENIED because a freshly granted admin
    role takes up to a minute to propagate (observed: denied at 0s, allowed at ~30s)."""
    deadline = time.monotonic() + wait_seconds
    while True:
        try:
            created = api("post", SCIM_GROUPS, {"schemas": [SCIM_SCHEMA], "displayName": name})
            return created["id"]
        except ApiError as exc:
            message = str(exc)
            if "already exists" in message:      # lost a race with another run: that is fine
                existing = find_group(name)
                if existing:
                    return existing
            if "PERMISSION_DENIED" in message and time.monotonic() < deadline:
                print(f"  not allowed yet (admin role may still be propagating); "
                      f"retrying in {RETRY_SLEEP_SECONDS}s")
                time.sleep(RETRY_SLEEP_SECONDS)
                continue
            raise


def main() -> None:
    global PROFILE
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    parser.add_argument("--profile", default="", help="CLI profile (default: DATABRICKS_* env vars)")
    parser.add_argument("--wait", type=int, default=180,
                        help="max seconds to wait for a new admin role to take effect (default 180)")
    parser.add_argument("--validate-only", action="store_true",
                        help="check the config file only; no credentials, no API calls (used on PRs)")
    args = parser.parse_args()
    PROFILE = args.profile

    groups = load_groups(args.config)
    print(f"Config OK: {len(groups)} group(s): {', '.join(groups)}")
    if args.validate_only:
        return

    failed = False
    for name in groups:
        try:
            group_id = find_group(name)
            if group_id:
                print(f"exists   {name} (id {group_id})")
                continue
            group_id = create_group(name, args.wait)
            print(f"created  {name} (id {group_id})")
        except ApiError as exc:
            failed = True
            print(f"FAILED   {name}: {exc}", file=sys.stderr)
    if failed:
        sys.exit("Identity bootstrap failed. If this is a permission error, the service principal "
                 "is missing its one-time setup: see README, 'Identity bootstrap'.")


if __name__ == "__main__":
    main()
