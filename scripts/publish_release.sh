#!/usr/bin/env bash
# End-to-end release publisher for UNOFFICIAL LineageOS 24.0 builds (veux/peux).
#
# What this script does:
#   1. Validates CLI options, git ref format, required tools (gh, python3,
#      sha256sum, git), GitHub CLI auth, and git commit-signing config before
#      making any remote writes.
#   2. Locates all 8 release artifacts in --out-dir, validates both checksum
#      files strictly (exact basenames, exact 5 images, no directory prefixes
#      or extra files), and runs `sha256sum -c --strict`.
#   3. Reuses scripts/generate_ota_json.py's validators directly to check
#      META-INF/com/android/metadata and existing ota/veux.json (single source
#      of truth — prevents post-upload OTA JSON failures).
#   4. Confirms `origin` matches --repo, the working tree is clean, the target
#      GitHub Release does not already exist, and remote branch ota/<tag> does
#      not already exist (distinguishing exit 2 vs network/auth failures).
#   5. Generates structured Markdown release notes (with inline SHA-256 sums and
#      Virtual A/B install reminder), prints a summary, and asks for [y/N]
#      confirmation (unless --yes or --dry-run is passed).
#   6. Publishes the GitHub Release and uploads all 8 assets via `gh`.
#   7. Unless --skip-ota-pr or --draft is set, branches ota/<tag> off origin/main,
#      runs scripts/generate_ota_json.py, signs & pushes the commit, and opens
#      a Pull Request into `main` (with recovery instructions if any step after
#      release upload fails).
#
# Prerequisites:
#   - GitHub CLI (`gh`) installed and authenticated (`gh auth login`)
#   - Git commit signing configured (`user.signingkey`, used for `git commit -S`)
#
# Run `./scripts/publish_release.sh --help` for options.

set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults & Usage
# ---------------------------------------------------------------------------
TAG=""
OUT_DIR=""
REPO="qtdzz/lineage-veux-unofficial"
DRAFT=0
SKIP_OTA_PR=0
DRY_RUN=0
ASSUME_YES=0

REQUIRED_IMAGES=(
    boot.img
    vendor_boot.img
    dtbo.img
    vbmeta.img
    vbmeta_system.img
)

usage() {
    cat <<EOF
Usage: $0 --tag YYYYMMDD --out-dir PATH [OPTIONS]

Verify checksums, publish a GitHub Release with all 8 ROM assets, and open a
signed Pull Request updating ota/veux.json for LineageOS Updater.

Required:
  --tag YYYYMMDD     GitHub Release tag matching the OTA zip date (e.g. 20261228)
  --out-dir PATH     Directory containing the OTA zip, .sha256sum, 5 .img files,
                     and images.sha256sum

Options:
  --repo OWNER/REPO  Target GitHub repository (default: ${REPO})
  --draft            Create the GitHub Release as a draft (automatically skips
                     the OTA PR so phones never see HTTP 404 draft asset URLs)
  --skip-ota-pr      Only create the GitHub Release and upload assets
  --dry-run          Run all local checks and print planned actions without
                     modifying GitHub or git state
  --yes              Skip interactive [y/N] confirmation prompt
  -h, --help         Show this help message and exit
EOF
}

require_opt_value() {
    local opt="$1"
    local argc="$2"
    local val="${3:-}"
    if [[ "$argc" -lt 2 || -z "$val" || "$val" == -* ]]; then
        echo "ERROR: Option '${opt}' requires a non-empty value." >&2
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Argument Parsing & Validation
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag)
            require_opt_value "$1" "$#" "${2:-}"
            TAG="$2"
            shift 2
            ;;
        --tag=*)
            TAG="${1#*=}"
            require_opt_value "--tag" 2 "$TAG"
            shift
            ;;
        --out-dir)
            require_opt_value "$1" "$#" "${2:-}"
            OUT_DIR="$2"
            shift 2
            ;;
        --out-dir=*)
            OUT_DIR="${1#*=}"
            require_opt_value "--out-dir" 2 "$OUT_DIR"
            shift
            ;;
        --repo)
            require_opt_value "$1" "$#" "${2:-}"
            REPO="$2"
            shift 2
            ;;
        --repo=*)
            REPO="${1#*=}"
            require_opt_value "--repo" 2 "$REPO"
            shift
            ;;
        --draft)
            DRAFT=1
            shift
            ;;
        --skip-ota-pr)
            SKIP_OTA_PR=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --yes)
            ASSUME_YES=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            echo "Run '$0 --help' for usage." >&2
            exit 1
            ;;
    esac
done

if [[ -z "$TAG" ]]; then
    echo "ERROR: --tag is required." >&2
    exit 1
fi
if [[ ! "$TAG" =~ ^[0-9]{8}$ ]]; then
    echo "ERROR: Invalid --tag '${TAG}': expected 8-digit build date YYYYMMDD (e.g. 20261228)." >&2
    exit 1
fi

if [[ -z "$OUT_DIR" ]]; then
    echo "ERROR: --out-dir is required." >&2
    exit 1
fi
if [[ ! -d "$OUT_DIR" ]]; then
    echo "ERROR: --out-dir directory not found: '${OUT_DIR}'." >&2
    exit 1
fi
OUT_DIR="$(cd -P "$OUT_DIR" && pwd)"

if [[ ! "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "ERROR: Invalid --repo '${REPO}': expected 'owner/repo' (not a full URL)." >&2
    exit 1
fi

# Never open an OTA PR pointing at a draft release: draft assets return HTTP 404
# to unauthenticated devices running LineageOS Updater.
DO_OTA_PR=1
if [[ "$SKIP_OTA_PR" -eq 1 ]]; then
    DO_OTA_PR=0
elif [[ "$DRAFT" -eq 1 ]]; then
    echo "==> Note: --draft disables the OTA PR (draft release assets are not publicly downloadable)."
    DO_OTA_PR=0
fi

# ---------------------------------------------------------------------------
# Path Resolution & Tool Preflight Checks
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -P "${SCRIPT_DIR}/.." && pwd)"
OTA_SCRIPT="${REPO_ROOT}/scripts/generate_ota_json.py"
OTA_JSON="${REPO_ROOT}/ota/veux.json"
OTA_BRANCH="ota/${TAG}"

for tool in python3 sha256sum git; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "ERROR: Required tool '${tool}' not found in PATH." >&2
        exit 1
    fi
done

if ! git check-ref-format "refs/tags/${TAG}" >/dev/null 2>&1 || \
   ! git check-ref-format "refs/heads/${OTA_BRANCH}" >/dev/null 2>&1; then
    echo "ERROR: Invalid git ref name derived from --tag '${TAG}'." >&2
    exit 1
fi

if [[ ! -f "$OTA_SCRIPT" ]]; then
    echo "ERROR: OTA JSON script not found: ${OTA_SCRIPT}" >&2
    exit 1
fi

HAS_GH=0
if command -v gh >/dev/null 2>&1; then
    HAS_GH=1
fi

if [[ "$DRY_RUN" -eq 0 ]]; then
    if [[ "$HAS_GH" -eq 0 ]]; then
        echo "ERROR: GitHub CLI ('gh') is not installed." >&2
        echo "Install it (e.g. 'sudo pacman -S github-cli' or 'sudo apt install gh') and run 'gh auth login'." >&2
        exit 1
    fi
    if ! gh auth status --hostname github.com >/dev/null 2>&1; then
        echo "ERROR: GitHub CLI is not authenticated to github.com. Run 'gh auth login' first." >&2
        exit 1
    fi
elif [[ "$HAS_GH" -eq 0 ]]; then
    echo "==> Note: 'gh' not found in PATH (allowed during --dry-run; required for live publishing)."
fi

# ---------------------------------------------------------------------------
# Locate Artifacts & Strictly Validate Checksum Files
# ---------------------------------------------------------------------------
shopt -s nullglob
matching_zips=("${OUT_DIR}"/lineage-*-"${TAG}"-UNOFFICIAL-veux.zip)
shopt -u nullglob

if [[ ${#matching_zips[@]} -ne 1 ]]; then
    echo "ERROR: Expected exactly 1 OTA zip matching 'lineage-*-${TAG}-UNOFFICIAL-veux.zip' in '${OUT_DIR}', found ${#matching_zips[@]}." >&2
    exit 1
fi

ZIP_PATH="${matching_zips[0]}"
# Guard against symlinked zips whose resolved target basename differs —
# generate_ota_json.py resolves symlinks before forming the release asset URL.
ZIP_RESOLVED="$(realpath "$ZIP_PATH")"
if [[ "$(basename "$ZIP_PATH")" != "$(basename "$ZIP_RESOLVED")" ]]; then
    echo "ERROR: OTA zip symlink basename '$(basename "$ZIP_PATH")' differs from target '$(basename "$ZIP_RESOLVED")'." >&2
    echo "Rename or pass the canonical file directly so the uploaded asset matches ota/veux.json." >&2
    exit 1
fi

ZIP_NAME="$(basename "$ZIP_PATH")"
ZIP_SHA="${ZIP_PATH}.sha256sum"
IMAGES_SHA="${OUT_DIR}/images.sha256sum"

if [[ ! -f "$ZIP_SHA" ]]; then
    echo "ERROR: Missing zip checksum file: ${ZIP_SHA}" >&2
    exit 1
fi
if [[ ! -f "$IMAGES_SHA" ]]; then
    echo "ERROR: Missing images checksum file: ${IMAGES_SHA}" >&2
    exit 1
fi

ASSETS=("$ZIP_PATH" "$ZIP_SHA")
for img in "${REQUIRED_IMAGES[@]}"; do
    img_path="${OUT_DIR}/${img}"
    if [[ ! -f "$img_path" ]]; then
        echo "ERROR: Missing required image: ${img_path}" >&2
        exit 1
    fi
    ASSETS+=("$img_path")
done
ASSETS+=("$IMAGES_SHA")

echo "==> Validating checksum file contents and SHA-256 digests..."
# Enforce exact basenames (no paths, no ./, no CRLF, no missing/extra/duplicate entries)
# before embedding checksum contents into public GitHub Release notes.
python3 - "$ZIP_SHA" "$ZIP_NAME" "$IMAGES_SHA" "${REQUIRED_IMAGES[@]}" <<'PY'
import re, sys
from pathlib import Path

LINE_RE = re.compile(r"^[0-9a-fA-F]{64} [ *]([^\s/\\]+)$")

def parse_sha_file(path: Path) -> list[str]:
    try:
        raw = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        print(f"ERROR: Cannot read checksum file '{path}': {exc}", file=sys.stderr)
        raise SystemExit(1)
    if "\r" in raw:
        print(f"ERROR: Checksum file '{path}' contains CRLF line endings.", file=sys.stderr)
        raise SystemExit(1)
    names = []
    for idx, line in enumerate(raw.splitlines(), start=1):
        m = LINE_RE.match(line)
        if not m:
            print(f"ERROR: Malformed or path-prefixed line #{idx} in '{path}': {line!r}", file=sys.stderr)
            raise SystemExit(1)
        names.append(m.group(1))
    return names

zip_sha_path = Path(sys.argv[1])
expected_zip = sys.argv[2]
images_sha_path = Path(sys.argv[3])
expected_images = sys.argv[4:]

zip_names = parse_sha_file(zip_sha_path)
if zip_names != [expected_zip]:
    print(f"ERROR: '{zip_sha_path}' must contain exactly [{expected_zip!r}] (got {zip_names}).", file=sys.stderr)
    raise SystemExit(1)

img_names = parse_sha_file(images_sha_path)
if len(img_names) != len(set(img_names)) or set(img_names) != set(expected_images):
    print(
        f"ERROR: '{images_sha_path}' must list exactly the 5 images {sorted(expected_images)} "
        f"with no duplicates or extras (got {img_names}).",
        file=sys.stderr,
    )
    raise SystemExit(1)
PY

(
    cd "$OUT_DIR"
    sha256sum -c --strict "$(basename "$ZIP_SHA")"
    sha256sum -c --strict images.sha256sum
)

# ---------------------------------------------------------------------------
# Validate OTA Metadata & Existing ota/veux.json (Reusing generate_ota_json.py)
# ---------------------------------------------------------------------------
echo "==> Validating OTA metadata and existing ota/veux.json via generate_ota_json.py..."
META_LINES="$(python3 -B - "${REPO_ROOT}/scripts" "$ZIP_PATH" "$OTA_JSON" "$DO_OTA_PR" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
import generate_ota_json as goj

zip_path = Path(sys.argv[2])
ota_json = Path(sys.argv[3])
check_feed = sys.argv[4] == "1"

try:
    version = goj.resolve_version(zip_path.name, None)
    meta = goj.parse_ota_metadata(zip_path)
    timestamp, sdk_level, patch_level, _ = goj.validate_metadata(meta, "veux")
    if check_feed:
        goj.load_existing_feed(ota_json)
except ValueError as exc:
    print(f"ERROR: {exc}", file=sys.stderr)
    raise SystemExit(1)

print(version)
print(sdk_level)
print(patch_level)
print(timestamp)
PY
)"
mapfile -t META_ARR <<< "$META_LINES"
VERSION="${META_ARR[0]}"
SDK_LEVEL="${META_ARR[1]}"
PATCH_LEVEL="${META_ARR[2]}"
BUILD_TS="${META_ARR[3]}"

# ---------------------------------------------------------------------------
# Git Repo, Signing & Remote Conflict Preflight Checks
# ---------------------------------------------------------------------------
if [[ "$DO_OTA_PR" -eq 1 ]]; then
    if ! git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        echo "ERROR: '${REPO_ROOT}' is not a git repository (required for OTA PR)." >&2
        exit 1
    fi
    if [[ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]]; then
        echo "ERROR: Working tree in '${REPO_ROOT}' is not clean. Commit or stash changes before running (or pass --skip-ota-pr)." >&2
        exit 1
    fi
    if git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/${OTA_BRANCH}"; then
        echo "ERROR: Local branch '${OTA_BRANCH}' already exists in '${REPO_ROOT}'." >&2
        exit 1
    fi

    # Verify origin matches --repo so we never push ota/<tag> to the wrong remote.
    ORIGIN_URL="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null || true)"
    if [[ -z "$ORIGIN_URL" ]]; then
        echo "ERROR: Git remote 'origin' is not configured in '${REPO_ROOT}'." >&2
        exit 1
    fi
    ORIGIN_SLUG="$(echo "$ORIGIN_URL" | sed -E 's#^(git@github\.com:|https://github\.com/|ssh://git@github\.com/)##; s#\.git$##')"
    if [[ "$ORIGIN_SLUG" != "$REPO" ]]; then
        echo "ERROR: Git remote 'origin' (${ORIGIN_SLUG}) does not match --repo (${REPO})." >&2
        echo "Update origin or pass --skip-ota-pr to publish the release without an OTA PR." >&2
        exit 1
    fi

    # Preflight commit-signing key configuration before uploading 1.3 GiB.
    if ! git -C "$REPO_ROOT" config --get user.signingkey >/dev/null 2>&1; then
        echo "ERROR: git 'user.signingkey' is not configured in '${REPO_ROOT}' (required for 'git commit -S')." >&2
        echo "Configure SSH/GPG signing or pass --skip-ota-pr." >&2
        exit 1
    fi
fi

# Verify remote state only on live runs so --dry-run stays strictly offline/local.
if [[ "$DRY_RUN" -eq 0 ]]; then
    if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
        echo "ERROR: GitHub Release '${TAG}' already exists in '${REPO}'. Aborting to avoid overwriting." >&2
        exit 1
    fi
    if [[ "$DO_OTA_PR" -eq 1 ]]; then
        LS_RC=0
        LS_OUT="$(git -C "$REPO_ROOT" ls-remote --exit-code --heads origin "refs/heads/${OTA_BRANCH}" 2>&1)" || LS_RC=$?
        if [[ "$LS_RC" -eq 0 ]]; then
            echo "ERROR: Remote branch '${OTA_BRANCH}' already exists on origin." >&2
            exit 1
        elif [[ "$LS_RC" -ne 2 ]]; then
            echo "ERROR: Failed to query remote branches on origin (exit ${LS_RC}): ${LS_OUT}" >&2
            exit 1
        fi
    fi
    TAG_RC=0
    TAG_OUT="$(git -C "$REPO_ROOT" ls-remote --exit-code --tags origin "refs/tags/${TAG}" 2>&1)" || TAG_RC=$?
    if [[ "$TAG_RC" -eq 0 ]]; then
        echo "WARNING: Git tag '${TAG}' already exists on origin; gh release create will attach to it." >&2
    elif [[ "$TAG_RC" -ne 2 ]]; then
        echo "ERROR: Failed to query remote tags on origin (exit ${TAG_RC}): ${TAG_OUT}" >&2
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# Generate Release Notes & Cleanup / Recovery Trap
# ---------------------------------------------------------------------------
NOTES_FILE="$(mktemp "${TMPDIR:-/tmp}/lineage-release-notes.XXXXXX")"
RELEASE_CREATED=0
OTA_PR_DONE=0

cleanup() {
    local exit_code=$?
    rm -f "$NOTES_FILE"
    if [[ "$exit_code" -ne 0 && "$RELEASE_CREATED" -eq 1 && "$DO_OTA_PR" -eq 1 && "$OTA_PR_DONE" -eq 0 ]]; then
        cat >&2 <<RECOVERY

========================================================================
PARTIAL FAILURE: GitHub Release '${TAG}' WAS already published, but the
OTA Pull Request step failed (exit ${exit_code}).

Release URL: https://github.com/${REPO}/releases/tag/${TAG}
Repo path:   ${REPO_ROOT}
Branch:      $(git -C "$REPO_ROOT" branch --show-current 2>/dev/null || echo unknown)

Do NOT re-run publish_release.sh (the release already exists).
Finish the OTA PR manually:
  cd '${REPO_ROOT}'
  git status
  # Ensure ota/${TAG} is branched off origin/main and ota/veux.json is updated:
  python3 ./scripts/generate_ota_json.py '${ZIP_PATH}' --tag '${TAG}' --repo '${REPO}' --output ota/veux.json
  git add ota/veux.json
  git commit -S -m 'ota: Publish ${TAG} build for veux/peux'
  git push -u origin '${OTA_BRANCH}'
  gh pr create --repo '${REPO}' --base main --head '${OTA_BRANCH}' --title 'ota: Publish ${TAG} build for veux/peux'
========================================================================
RECOVERY
    fi
}
trap cleanup EXIT

RELEASE_TITLE="LineageOS ${VERSION} (${TAG}) — UNOFFICIAL for veux/peux"
ZIP_SHA_CONTENT="$(<"$ZIP_SHA")"
IMAGES_SHA_CONTENT="$(<"$IMAGES_SHA")"

cat > "$NOTES_FILE" <<EOF
> **UNOFFICIAL COMMUNITY BUILD** — Not affiliated with or endorsed by the LineageOS Project. Flash at your own risk and verify SHA-256 checksums before flashing.

## Build Details
- **LineageOS:** \`${VERSION}\` (Android 17, SDK \`${SDK_LEVEL}\`)
- **Security Patch:** \`${PATCH_LEVEL}\`
- **Build Timestamp:** \`${BUILD_TS}\`
- **Devices:** \`veux\` / \`peux\` (Snapdragon 695 5G / \`sm6375\`)
- **Signing:** Privately signed release keys (\`release-keys\`) — dirty-flashable over previous builds from this repository
- **Stack:** Pure LineageOS (\`Aperture\`, \`AudioFX\`, \`DSPVolumeSynchronizer\`, built-in OTA Updater)

## Install Notes
- **Updating from an earlier release signed with this repository's keys:** Use **Settings → System → System updates** (once the OTA PR merges) or dirty-sideload in Recovery. *(If using MindTheGapps and sideloading manually, reboot to recovery after sideloading the ROM before re-sideloading MindTheGapps.)*
- **Clean install / switching from \`test-keys\` or another ROM:** Flash \`boot.img\`, \`dtbo.img\`, \`vendor_boot.img\` (plus \`vbmeta.img\` / \`vbmeta_system.img\` if coming from stock HyperOS/MIUI), reboot to recovery, **Format data FIRST**, then sideload \`${ZIP_NAME}\`. *(Virtual A/B warning: do **not** format data after sideloading.)*

## SHA-256 Checksums
\`\`\`text
${ZIP_SHA_CONTENT}
${IMAGES_SHA_CONTENT}
\`\`\`
EOF

# ---------------------------------------------------------------------------
# Summary, Dry-Run Preview & Confirmation
# ---------------------------------------------------------------------------
echo ""
echo "=== Release Plan ==="
echo "  Repository:  ${REPO}"
echo "  Tag:         ${TAG}"
echo "  Title:       ${RELEASE_TITLE}"
echo "  Mode:        $([[ "$DRAFT" -eq 1 ]] && echo "DRAFT" || echo "PUBLISHED")"
echo "  OTA PR:      $([[ "$DO_OTA_PR" -eq 1 ]] && echo "YES (${OTA_BRANCH} -> main)" || echo "SKIPPED")"
echo "  Assets (8):"
for asset in "${ASSETS[@]}"; do
    printf "    - %s (%s)\n" "$(basename "$asset")" "$(du -h "$asset" | awk '{print $1}')"
done
echo ""
echo "--- Generated Release Notes ---"
cat "$NOTES_FILE"
echo "-------------------------------"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo ""
    echo "[DRY-RUN] Checks passed. Commands that would run:"
    draft_flag=""
    [[ "$DRAFT" -eq 1 ]] && draft_flag=" --draft"
    echo "  gh release create '${TAG}' --repo '${REPO}' --title '${RELEASE_TITLE}' --notes-file <notes>${draft_flag} <8 assets>"
    if [[ "$DO_OTA_PR" -eq 1 ]]; then
        echo "  git -C '${REPO_ROOT}' fetch origin main"
        echo "  git -C '${REPO_ROOT}' checkout -b '${OTA_BRANCH}' origin/main"
        echo "  python3 '${OTA_SCRIPT}' '${ZIP_PATH}' --tag '${TAG}' --repo '${REPO}' --output '${OTA_JSON}'"
        echo "  git -C '${REPO_ROOT}' add ota/veux.json"
        echo "  git -C '${REPO_ROOT}' commit -S -m 'ota: Publish ${TAG} build for veux/peux'"
        echo "  git -C '${REPO_ROOT}' push -u origin '${OTA_BRANCH}'"
        echo "  gh pr create --repo '${REPO}' --base main --head '${OTA_BRANCH}' --title 'ota: Publish ${TAG} build for veux/peux' --body '...'"
    fi
    exit 0
fi

if [[ "$ASSUME_YES" -eq 0 ]]; then
    echo ""
    read -r -p "Proceed with publishing release '${TAG}' to '${REPO}'? [y/N]: " CONFIRM
    if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
        echo "Aborted."
        exit 0
    fi
fi

# ---------------------------------------------------------------------------
# Publish GitHub Release & Upload All 8 Assets
# ---------------------------------------------------------------------------
echo ""
echo "==> Creating GitHub Release '${TAG}' and uploading 8 assets..."
GH_RELEASE_ARGS=(
    release create "$TAG"
    --repo "$REPO"
    --title "$RELEASE_TITLE"
    --notes-file "$NOTES_FILE"
)
if [[ "$DRAFT" -eq 1 ]]; then
    GH_RELEASE_ARGS+=(--draft)
fi
gh "${GH_RELEASE_ARGS[@]}" "${ASSETS[@]}"
RELEASE_CREATED=1
echo "==> GitHub Release '${TAG}' created."

# ---------------------------------------------------------------------------
# Create Signed OTA Feed PR (Skipped for --draft or --skip-ota-pr)
# ---------------------------------------------------------------------------
if [[ "$DO_OTA_PR" -eq 1 ]]; then
    echo ""
    echo "==> Updating ota/veux.json on branch '${OTA_BRANCH}'..."
    git -C "$REPO_ROOT" fetch origin main
    git -C "$REPO_ROOT" checkout -b "$OTA_BRANCH" origin/main

    python3 "$OTA_SCRIPT" \
        "$ZIP_PATH" \
        --tag "$TAG" \
        --repo "$REPO" \
        --output "$OTA_JSON"

    git -C "$REPO_ROOT" add ota/veux.json
    if git -C "$REPO_ROOT" diff --cached --quiet; then
        echo "WARNING: ota/veux.json had no changes (entry may already exist or was pruned by --max-entries); skipping PR." >&2
        OTA_PR_DONE=1
    else
        git -C "$REPO_ROOT" status --short
        git -C "$REPO_ROOT" commit -S -m "ota: Publish ${TAG} build for veux/peux"
        git -C "$REPO_ROOT" push -u origin "$OTA_BRANCH"

        PR_BODY="Publishes the \`${TAG}\` LineageOS \`${VERSION}\` (Android 17, security patch \`${PATCH_LEVEL}\`) release in \`ota/veux.json\`.

- Release: https://github.com/${REPO}/releases/tag/${TAG}
- Package: \`${ZIP_NAME}\` (checksums verified locally before upload)

Merging this PR makes the update live in **Settings → System → System updates**."

        PR_URL="$(gh pr create \
            --repo "$REPO" \
            --base main \
            --head "$OTA_BRANCH" \
            --title "ota: Publish ${TAG} build for veux/peux" \
            --body "$PR_BODY")"
        OTA_PR_DONE=1

        echo ""
        echo "=== DONE ==="
        echo "Release: https://github.com/${REPO}/releases/tag/${TAG}"
        echo "OTA PR:  ${PR_URL}"
        echo "Once the PR is merged to main, refresh System updates on your device."
    fi
else
    echo ""
    echo "=== DONE ==="
    echo "Release: https://github.com/${REPO}/releases/tag/${TAG}"
    if [[ "$DRAFT" -eq 1 ]]; then
        echo "Note: Release was created as a draft; publish it and update ota/veux.json via PR when ready."
    fi
fi
