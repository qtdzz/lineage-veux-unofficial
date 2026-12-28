#!/usr/bin/env python3
"""Generate or update a LineageOS 24 API v2 OTA JSON feed (e.g. ota/veux.json).

LineageOS 24 `packages/apps/Updater` expects:
  - A top-level JSON array (`List<NetworkUpdate>`), NOT the legacy v1
    `{"response": [...]}` wrapper.
  - The JSON URL itself to be served over HTTPS with zero redirects
    (`UpdatesNetworkDataSource.kt` sets `.followRedirects(false)`).
    `raw.githubusercontent.com` satisfies this directly.
  - `files[0].url` to point to the downloadable OTA zip (GitHub Releases
    asset URLs are fine because `HttpURLConnectionClient` follows redirects).
  - Optional `ota_property_files` copied from `META-INF/com/android/metadata`
    so A/B devices can stream updates directly without extra local storage.

All cheap CLI, metadata, and existing-feed validations run before streaming
the ~1.3 GiB zip for SHA-256 hashing, and writes are performed atomically so
an interrupted run can never corrupt an existing feed file.

Requires Python 3.9+ standard library only (no third-party packages).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import tempfile
import urllib.parse
import zipfile
from pathlib import Path
from typing import Any

# Regex validators for CLI args and OTA metadata fields.
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
PROP_FILE_TOKEN_RE = re.compile(r"^[^:,\s]+:\d+:\d+$")
LINEAGE_ZIP_RE = re.compile(
    r"^lineage-(\d+\.\d+)-(\d{8})-([A-Za-z0-9_]+)-([A-Za-z0-9_]+)\.zip$"
)

# Chunk size for streaming SHA-256 hashing of large OTA packages.
HASH_CHUNK_BYTES = 1024 * 1024


def sha256_file(path: Path) -> str:
    """Compute the lowercase hex SHA-256 digest of a file without loading it into RAM."""
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(HASH_CHUNK_BYTES), b""):
            digest.update(chunk)
    return digest.hexdigest()


def parse_ota_metadata(zip_path: Path) -> dict[str, str]:
    """Read `META-INF/com/android/metadata` from an OTA zip into a key/value dict.

    Raises ValueError with an actionable message for corrupt zips, non-OTA zips,
    or unreadable metadata entries.
    """
    try:
        with zipfile.ZipFile(zip_path, "r") as zf:
            raw = zf.read("META-INF/com/android/metadata").decode("utf-8")
    except zipfile.BadZipFile as exc:
        raise ValueError(f"Not a valid zip archive: {zip_path} ({exc})") from exc
    except KeyError as exc:
        raise ValueError(
            f"Missing META-INF/com/android/metadata in {zip_path} (is this a LineageOS OTA zip?)"
        ) from exc
    except UnicodeDecodeError as exc:
        raise ValueError(f"Metadata in {zip_path} is not valid UTF-8: {exc}") from exc
    except OSError as exc:
        raise ValueError(f"Unable to read {zip_path}: {exc}") from exc

    meta: dict[str, str] = {}
    for line in raw.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        meta[key.strip()] = value.strip()
    return meta


def _parse_positive_int(meta: dict[str, str], key: str) -> int:
    """Parse a required metadata field as a strictly positive integer."""
    raw = meta.get(key, "")
    if not raw:
        raise ValueError(f"Missing or empty metadata key: {key}")
    try:
        value = int(raw)
    except ValueError as exc:
        raise ValueError(f"Metadata key '{key}' must be an integer (got: {raw!r})") from exc
    if value <= 0:
        raise ValueError(f"Metadata key '{key}' must be > 0 (got: {value})")
    return value


def validate_metadata(
    meta: dict[str, str], expected_device: str
) -> tuple[int, int, str, str | None]:
    """Validate OTA metadata compatibility and extract typed API v2 fields.

    Returns `(timestamp, sdk_level, patch_level, ota_property_files)`.
    """
    # Reject incremental OTAs — this feed publishes full A/B packages only.
    if meta.get("pre-build") or meta.get("pre-build-incremental"):
        raise ValueError(
            "Incremental OTA detected (pre-build / pre-build-incremental present); "
            "only full OTA zips are supported in this feed."
        )

    # Confirm the zip targets an A/B (Virtual A/B) device layout.
    ota_type = meta.get("ota-type", "")
    if ota_type != "AB":
        raise ValueError(
            f"Expected full A/B OTA package (ota-type=AB), got ota-type={ota_type!r}."
        )

    # Guard against accidentally publishing another device's zip into ota/veux.json.
    if expected_device:
        pre_devices = [d.strip() for d in meta.get("pre-device", "").split(",") if d.strip()]
        if expected_device not in pre_devices:
            raise ValueError(
                f"Device mismatch: expected '{expected_device}' in pre-device "
                f"(got: {pre_devices or 'missing'}). Pass --device '' to bypass."
            )

    timestamp = _parse_positive_int(meta, "post-timestamp")
    sdk_level = _parse_positive_int(meta, "post-sdk-level")

    patch_level = meta.get("post-security-patch-level", "")
    if not DATE_RE.match(patch_level):
        raise ValueError(
            "Metadata key 'post-security-patch-level' must match YYYY-MM-DD "
            f"(got: {patch_level!r})."
        )

    # Validate optional streaming metadata (`name:offset:size,...`) as parsed by
    # packages/apps/Updater NetworkUpdate.kt.
    ota_prop_files_raw = meta.get("ota-property-files", "").strip()
    ota_prop_files: str | None = None
    if ota_prop_files_raw:
        tokens = [tok.strip() for tok in ota_prop_files_raw.split(",") if tok.strip()]
        bad_tokens = [tok for tok in tokens if not PROP_FILE_TOKEN_RE.match(tok)]
        if not tokens or bad_tokens:
            raise ValueError(
                f"Invalid ota-property-files token(s): {bad_tokens or ota_prop_files_raw!r}"
            )
        ota_prop_files = ",".join(tokens)

    return timestamp, sdk_level, patch_level, ota_prop_files


def load_existing_feed(path: Path) -> list[dict[str, Any]]:
    """Load and validate an existing API v2 OTA JSON array.

    Refuses to silently discard non-list roots (e.g., legacy v1 objects) or
    corrupt/malformed entries so an existing feed is never overwritten blindly.
    """
    if not path.exists():
        return []
    if path.is_dir():
        raise ValueError(f"Output path is a directory, not a file: {path}")

    try:
        loaded = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"Failed to read/parse existing OTA JSON '{path}': {exc}") from exc

    if not isinstance(loaded, list):
        raise ValueError(
            f"Existing OTA JSON '{path}' must be a top-level array (API v2), "
            f"got {type(loaded).__name__}."
        )

    for idx, entry in enumerate(loaded):
        if not isinstance(entry, dict):
            raise ValueError(
                f"Existing OTA JSON '{path}' entry #{idx} must be an object, "
                f"got {type(entry).__name__}."
            )
        # In Python `isinstance(True, int)` is True, so check exact type `int`.
        if type(entry.get("datetime")) is not int:
            raise ValueError(
                f"Existing OTA JSON '{path}' entry #{idx} has invalid 'datetime' "
                f"(expected int, got {entry.get('datetime')!r})."
            )
        files = entry.get("files")
        if (
            not isinstance(files, list)
            or not files
            or not all(
                isinstance(f, dict) and isinstance(f.get("filename"), str) and f["filename"]
                for f in files
            )
        ):
            raise ValueError(
                f"Existing OTA JSON '{path}' entry #{idx} has invalid 'files' list."
            )

    return loaded


def atomic_write_json(path: Path, data: list[dict[str, Any]]) -> None:
    """Write JSON atomically via a fsynced temp file in the target directory."""
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(data, indent=2) + "\n"
    tmp_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=path.parent,
            prefix=f".{path.name}.",
            suffix=".tmp",
            delete=False,
        ) as tmp:
            tmp_path = Path(tmp.name)
            tmp.write(payload)
            tmp.flush()
            os.fsync(tmp.fileno())
        os.replace(tmp_path, path)
    except Exception:
        if tmp_path is not None:
            try:
                tmp_path.unlink()
            except OSError:
                pass
        raise


def resolve_version(filename: str, explicit_version: str | None) -> str:
    """Auto-detect LineageOS version from standard zip names or validate --version."""
    match = LINEAGE_ZIP_RE.match(filename)
    detected = match.group(1) if match else None

    if explicit_version is not None:
        cleaned = explicit_version.strip()
        if not cleaned:
            raise ValueError("--version must not be empty.")
        if detected is not None and cleaned != detected:
            raise ValueError(
                f"--version '{cleaned}' does not match version '{detected}' "
                f"in filename '{filename}'."
            )
        return cleaned

    return detected if detected is not None else "24.0"


def build_arg_parser() -> argparse.ArgumentParser:
    """Define CLI arguments matching README.md usage."""
    parser = argparse.ArgumentParser(
        description="Generate/update a LineageOS 24 API v2 OTA JSON feed."
    )
    parser.add_argument("zip_path", type=Path, help="Path to built OTA .zip file")
    parser.add_argument(
        "--tag", required=True, help="GitHub Release tag (e.g. 20261227)"
    )
    parser.add_argument(
        "--repo",
        default="qtdzz/lineage-veux-unofficial",
        help="GitHub owner/repo hosting release assets (default: %(default)s)",
    )
    parser.add_argument(
        "--device",
        default="veux",
        help="Expected device codename in pre-device (default: %(default)s; pass '' to skip)",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=Path("ota/veux.json"),
        help="Destination JSON path (default: %(default)s)",
    )
    parser.add_argument(
        "--version",
        default=None,
        help="LineageOS version string (auto-detected from zip filename; fallback: 24.0)",
    )
    parser.add_argument(
        "--type",
        dest="release_type",
        default="unofficial",
        help="Release type matching ro.lineage.releasetype (default: %(default)s)",
    )
    parser.add_argument(
        "--max-entries",
        type=int,
        default=4,
        help="Maximum build entries to retain in the JSON array (default: %(default)s)",
    )
    return parser


def main() -> int:
    """Validate inputs, read zip metadata, hash the zip, and atomically update the feed."""
    args = build_arg_parser().parse_args()

    try:
        # 1. Validate CLI arguments before touching large files.
        tag = args.tag.strip()
        if not tag or any(ch.isspace() or ord(ch) < 32 for ch in tag) or ".." in tag:
            raise ValueError(
                f"Invalid --tag {args.tag!r}: must be non-empty without whitespace, "
                "control characters, or '..'."
            )

        repo = args.repo.strip()
        if not REPO_RE.match(repo):
            raise ValueError(
                f"Invalid --repo {args.repo!r}: expected 'owner/repo' (not a full URL)."
            )

        release_type = args.release_type.strip().lower()
        if not release_type:
            raise ValueError("--type must not be empty.")

        if args.max_entries < 1:
            raise ValueError(f"--max-entries must be >= 1 (got: {args.max_entries}).")

        expected_device = args.device.strip()

        # Resolve symlinks so pointing at e.g. `latest.zip -> lineage-24.0-...zip`
        # records the canonical release filename and URL.
        zip_path = args.zip_path.resolve()
        if not zip_path.is_file():
            raise ValueError(f"OTA zip not found: {zip_path}")

        filename = zip_path.name
        version = resolve_version(filename, args.version)

        # 2. Validate existing feed JSON and OTA metadata before hashing ~1.3 GiB.
        existing = load_existing_feed(args.output)
        meta = parse_ota_metadata(zip_path)
        timestamp, sdk_level, patch_level, ota_prop_files = validate_metadata(
            meta, expected_device
        )

        # 3. Compute zip size, SHA-256, and URL-encoded GitHub Releases asset URL.
        size = zip_path.stat().st_size
        digest = sha256_file(zip_path)
        encoded_tag = urllib.parse.quote(tag, safe="")
        encoded_filename = urllib.parse.quote(filename, safe="")
        download_url = (
            f"https://github.com/{repo}/releases/download/{encoded_tag}/{encoded_filename}"
        )

        file_entry: dict[str, Any] = {
            "filename": filename,
            "os_patch_level": patch_level,
            "os_sdk_level": sdk_level,
            "sha256": digest,
            "size": size,
            "url": download_url,
        }
        if ota_prop_files is not None:
            file_entry["ota_property_files"] = ota_prop_files

        # `type` is lowercased to align with packages/apps/Updater case-insensitive
        # matching against `ro.lineage.releasetype`.
        new_entry: dict[str, Any] = {
            "datetime": timestamp,
            "files": [file_entry],
            "type": release_type,
            "version": version,
        }

        # 4. Deduplicate against existing entries (by any filename in `files` or
        # matching build timestamp), sort newest-first, and cap list length.
        filtered = [
            entry
            for entry in existing
            if entry["datetime"] != timestamp
            and not any(f["filename"] == filename for f in entry["files"])
        ]
        combined = sorted(
            [new_entry, *filtered],
            key=lambda e: e["datetime"],
            reverse=True,
        )[: args.max_entries]

        # 5. Atomically persist the updated JSON feed.
        atomic_write_json(args.output, combined)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"ERROR: I/O failure updating '{args.output}': {exc}", file=sys.stderr)
        return 1

    if new_entry not in combined:
        print(
            f"WARNING: {filename} (datetime={timestamp}) was pruned because "
            f"{args.output} already holds {args.max_entries} newer entry/entries.",
            file=sys.stderr,
        )
    else:
        print(f"Updated {args.output} with {filename} ({len(combined)} entry/entries)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
