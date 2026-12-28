#!/usr/bin/env python3
"""Generate or update LineageOS 24 API v2 OTA JSON (ota/veux.json).

LineageOS 24 packages/apps/Updater expects a top-level JSON array (no
`{"response": [...]}` wrapper) served directly over HTTPS without redirects.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
import zipfile
from pathlib import Path


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_ota_metadata(zip_path: Path) -> dict[str, str]:
    with zipfile.ZipFile(zip_path, "r") as zf:
        raw = zf.read("META-INF/com/android/metadata").decode("utf-8")
    meta: dict[str, str] = {}
    for line in raw.splitlines():
        line = line.strip()
        if not line or "=" not in line:
            continue
        k, v = line.split("=", 1)
        meta[k.strip()] = v.strip()
    return meta


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Generate/update LineageOS 24 API v2 OTA feed JSON."
    )
    parser.add_argument("zip_path", type=Path, help="Path to built OTA .zip file")
    parser.add_argument(
        "--tag", required=True, help="GitHub Release tag (e.g. 20261227)"
    )
    parser.add_argument(
        "--repo",
        default="qtdzz/lineage-veux-unofficial",
        help="GitHub owner/repo hosting the release assets",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=Path("ota/veux.json"),
        help="Destination JSON path (default: ota/veux.json)",
    )
    parser.add_argument(
        "--version",
        default="24.0",
        help="LineageOS version string (default: 24.0)",
    )
    parser.add_argument(
        "--type",
        dest="release_type",
        default="unofficial",
        help="Release type matching ro.lineage.releasetype (default: unofficial)",
    )
    parser.add_argument(
        "--max-entries",
        type=int,
        default=4,
        help="Maximum build entries to keep in JSON (default: 4)",
    )
    args = parser.parse_args()

    zip_path = args.zip_path.resolve()
    if not zip_path.is_file():
        print(f"ERROR: OTA zip not found: {zip_path}", file=sys.stderr)
        return 1

    meta = parse_ota_metadata(zip_path)
    required_keys = ["post-timestamp", "post-sdk-level", "post-security-patch-level"]
    missing = [k for k in required_keys if k not in meta]
    if missing:
        print(f"ERROR: Missing metadata keys in zip: {missing}", file=sys.stderr)
        return 1

    filename = zip_path.name
    size = zip_path.stat().st_size
    digest = sha256_file(zip_path)
    download_url = (
        f"https://github.com/{args.repo}/releases/download/{args.tag}/{filename}"
    )

    file_entry: dict[str, object] = {
        "filename": filename,
        "os_patch_level": meta["post-security-patch-level"],
        "os_sdk_level": int(meta["post-sdk-level"]),
        "sha256": digest,
        "size": size,
        "url": download_url,
    }
    if "ota-property-files" in meta:
        file_entry["ota_property_files"] = meta["ota-property-files"]

    new_entry = {
        "datetime": int(meta["post-timestamp"]),
        "files": [file_entry],
        "type": args.release_type.lower(),
        "version": args.version,
    }

    existing: list[dict] = []
    if args.output.is_file():
        loaded = json.loads(args.output.read_text(encoding="utf-8"))
        if isinstance(loaded, list):
            existing = loaded

    filtered = []
    for entry in existing:
        files = entry.get("files") or []
        fname = files[0].get("filename") if files else None
        if fname == filename or entry.get("datetime") == new_entry["datetime"]:
            continue
        filtered.append(entry)

    combined = [new_entry, *filtered]
    combined.sort(key=lambda e: int(e.get("datetime", 0)), reverse=True)
    combined = combined[: max(1, args.max_entries)]

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(combined, indent=2) + "\n", encoding="utf-8")
    print(f"Updated {args.output} with {filename} ({len(combined)} entry/entries)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
