"""Land the raw source file into the Unity Catalog volume (bronze.raw).

Simulates an upstream system delivering a file into the landing zone.
The file is copied byte-for-byte - never modified (the dataset's defects
are intentional and must reach bronze untouched).

Idempotent: always overwrites the same target path, so re-runs leave
exactly one copy of the file.
"""

import argparse
import hashlib
import os
import shutil


def sha256(path: str) -> str:
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--source", required=True, help="CSV in the deployed bundle files")
    p.add_argument("--target", required=True, help="/Volumes/<catalog>/bronze/raw/<file>")
    a = p.parse_args()

    os.makedirs(os.path.dirname(a.target), exist_ok=True)
    shutil.copyfile(a.source, a.target)

    # Prove the copy is byte-identical (shows up in the task output).
    src_hash, dst_hash = sha256(a.source), sha256(a.target)
    if src_hash != dst_hash:
        raise RuntimeError(f"Checksum mismatch: {src_hash} != {dst_hash}")
    print(f"Landed {a.source} -> {a.target} (sha256 {dst_hash[:12]}..., "
          f"{os.path.getsize(a.target)} bytes)")


if __name__ == "__main__":
    main()
