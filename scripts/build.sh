#!/usr/bin/env bash
# Reproducible LineageOS 24.0 (Android 17, UNOFFICIAL) build script for
# Xiaomi Redmi Note 11 Pro 5G / POCO X4 Pro 5G (veux / peux).
#
# Assumptions:
#   - Executed inside a prepared Linux build environment/VM with all LineageOS
#     build dependencies installed.
#   - The source tree is already initialized with:
#       repo init -u https://github.com/LineageOS/android.git -b lineage-24.0 --git-lfs
#   - Optional private signing keys live in <tree>/vendor/lineage-priv/keys
#     (never commit private keys to git).
#
# Run `./scripts/build.sh --help` for options and environment overrides.

# Strict mode catches errors, unset variables, and failed commands inside pipes
# for our own script logic. Note: AOSP's build/envsetup.sh, lunch, and m
# reference unset variables and perform non-fatal probes, so we temporarily
# relax `-eu` around those calls below.
set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults & Usage
# ---------------------------------------------------------------------------
DO_SYNC=0
# Cap default parallelism at 12 rather than $(nproc) to keep peak RAM usage
# predictable on build VMs/containers.
JOBS="${JOBS:-12}"
TREE="${LINEAGE_TREE:-$HOME/lineage-24}"
LOG_FILE="${LOG_FILE:-${HOME}/build_$(date +%Y%m%d_%H%M%S).log}"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Build an UNOFFICIAL LineageOS 24.0 OTA zip and fastboot images for veux/peux.

Options:
  --sync             Run 'repo sync' after installing veux.xml into local_manifests
  --jobs N           Parallel build jobs for 'm' (default: ${JOBS})
  --tree PATH        Path to initialized LineageOS 24 repo tree (default: ${TREE})
  --log PATH         Path to write full build log (default: \$HOME/build_<timestamp>.log)
  -h, --help         Show this help message and exit

Environment overrides:
  JOBS               Same as --jobs
  LINEAGE_TREE       Same as --tree
  LOG_FILE           Same as --log
  USE_CCACHE         Set to 0 to disable ccache even if installed (default: 1)
  CCACHE_DIR         ccache storage directory (default: \$HOME/.ccache)
EOF
}

# Helper to read and validate the value of an option that expects an argument.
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
        --sync)
            DO_SYNC=1
            shift
            ;;
        --jobs)
            require_opt_value "$1" "$#" "${2:-}"
            JOBS="$2"
            shift 2
            ;;
        --jobs=*)
            JOBS="${1#*=}"
            require_opt_value "--jobs" 2 "$JOBS"
            shift
            ;;
        --tree)
            require_opt_value "$1" "$#" "${2:-}"
            TREE="$2"
            shift 2
            ;;
        --tree=*)
            TREE="${1#*=}"
            require_opt_value "--tree" 2 "$TREE"
            shift
            ;;
        --log)
            require_opt_value "$1" "$#" "${2:-}"
            LOG_FILE="$2"
            shift 2
            ;;
        --log=*)
            LOG_FILE="${1#*=}"
            require_opt_value "--log" 2 "$LOG_FILE"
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

if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: --jobs / JOBS must be a positive integer (got: '${JOBS}')." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Path Resolution & Preflight Checks
# ---------------------------------------------------------------------------
# Resolve symlink-safe paths so invoking this script via a symlink still finds
# veux.xml in the repository root.
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -P "${SCRIPT_DIR}/.." && pwd)"
MANIFEST_SRC="${REPO_ROOT}/veux.xml"
MANIFEST_DST="${TREE}/.repo/local_manifests/veux.xml"

if [[ ! -d "${TREE}/.repo" ]]; then
    echo "ERROR: Initialized LineageOS repo tree not found at '${TREE}'." >&2
    echo "Initialize it first with 'repo init -u https://github.com/LineageOS/android.git -b lineage-24.0 --git-lfs'." >&2
    exit 1
fi

if [[ ! -f "$MANIFEST_SRC" ]]; then
    echo "ERROR: Device manifest not found at '${MANIFEST_SRC}'." >&2
    exit 1
fi

# Install or update veux.xml only when missing or changed so unchanged timestamps
# and local manual checks are left alone.
mkdir -p "${TREE}/.repo/local_manifests"
if [[ ! -f "$MANIFEST_DST" ]] || ! cmp -s "$MANIFEST_SRC" "$MANIFEST_DST"; then
    echo "==> Updating local manifest: ${MANIFEST_DST}"
    cp "$MANIFEST_SRC" "$MANIFEST_DST"
fi

cd "$TREE"

# ---------------------------------------------------------------------------
# Optional Repository Sync (--sync)
# ---------------------------------------------------------------------------
if [[ "$DO_SYNC" -eq 1 ]]; then
    if ! command -v repo >/dev/null 2>&1; then
        echo "ERROR: 'repo' tool not found in PATH; cannot run --sync." >&2
        exit 1
    fi
    echo "==> Syncing LineageOS 24 and veux/peux repositories..."
    # Flags:
    #   -c                Fetch only the current manifest branch (faster, less disk)
    #   -j8               Network fetch concurrency (kept separate from CPU --jobs)
    #   --force-sync      Recover cleanly if an upstream repo rebased or switched branch
    #   --no-clone-bundle Retained for compatibility with older repo versions
    #   --no-tags         Skip downloading release tags not required for builds
    repo sync -c -j8 --force-sync --no-clone-bundle --no-tags
fi

# Verify core files exist before sourcing envsetup.sh so missing syncs fail with
# an actionable hint rather than a cryptic AOSP error.
if [[ ! -f "${TREE}/build/envsetup.sh" || ! -d "${TREE}/device/xiaomi/veux" ]]; then
    echo "ERROR: Source tree appears incomplete (missing build/envsetup.sh or device/xiaomi/veux)." >&2
    echo "Re-run with '--sync' to fetch the repositories." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Signing Key Status Notice (Pre-Build)
# ---------------------------------------------------------------------------
# LineageOS automatically includes vendor/lineage-priv/keys/keys.mk via
# vendor/lineage/config/common.mk when present. Announce status up front so
# nobody waits through a full build expecting release-keys and gets test-keys.
KEYS_DIR="${TREE}/vendor/lineage-priv/keys"
if [[ -f "${KEYS_DIR}/keys.mk" ]]; then
    echo "==> Signing mode: PRIVATE RELEASE KEYS (${KEYS_DIR})"
else
    echo "==> Signing mode: DEFAULT AOSP test-keys (no ${KEYS_DIR}/keys.mk found)"
    echo "    Note: Switching from test-keys to private keys later requires formatting /data."
fi

# ---------------------------------------------------------------------------
# Build Environment Configuration
# ---------------------------------------------------------------------------
# Enable ccache when requested (default) and installed. Check command lookup
# explicitly so a missing ccache doesn't export USE_CCACHE=1 with empty CCACHE_EXEC.
if [[ "${USE_CCACHE:-1}" != "0" ]]; then
    if CCACHE_BIN="$(command -v ccache)"; then
        export USE_CCACHE=1
        export CCACHE_EXEC="$CCACHE_BIN"
        export CCACHE_DIR="${CCACHE_DIR:-$HOME/.ccache}"
        echo "==> ccache enabled: ${CCACHE_EXEC} (dir: ${CCACHE_DIR})"
    else
        echo "==> Note: ccache not found in PATH; building without ccache."
        unset USE_CCACHE CCACHE_EXEC
    fi
else
    echo "==> ccache disabled (USE_CCACHE=0)."
    unset USE_CCACHE CCACHE_EXEC
fi

# Android 17 cp2a enables SOONG_INCREMENTAL_ANALYSIS=true by default, which can
# OOM-kill soong_build (~63 GiB virtual memory) on systems with <64 GiB RAM.
export SOONG_INCREMENTAL_ANALYSIS=false

# Ensure an inherited WITH_ADB_INSECURE=true from a debug session never leaks
# ro.adb.secure=0 into a release build.
unset WITH_ADB_INSECURE

# ---------------------------------------------------------------------------
# Source AOSP Build Environment & Select Target
# ---------------------------------------------------------------------------
# Relax `-eu` around envsetup.sh and lunch because AOSP scripts reference unset
# variables (e.g., ZSH_VERSION) and run non-fatal shell checks.
set +eu
# shellcheck disable=SC1091
source build/envsetup.sh || {
    echo "ERROR: Failed to source build/envsetup.sh" >&2
    exit 1
}
# Target format: <product>-<release_config>-<variant>
#   lineage_veux -> unified target supporting both veux and peux SKUs
#   cp2a         -> Android 17 (LineageOS 24.0) release configuration
#   userdebug    -> standard LineageOS variant (Rooted Debugging toggleable in Settings)
lunch lineage_veux-cp2a-userdebug || {
    echo "ERROR: 'lunch lineage_veux-cp2a-userdebug' failed" >&2
    exit 1
}
set -eu

# ---------------------------------------------------------------------------
# Compile ROM (Clean Staged Outputs + Build Flashable OTA Zip)
# ---------------------------------------------------------------------------
mkdir -p "$(dirname "$LOG_FILE")"
echo "==> Building lineage_veux-cp2a-userdebug (jobs=${JOBS}, log=${LOG_FILE})..."

# Run `m` inside a forked subshell (NOT `bash -c` or `/usr/bin/time`) so it
# inherits the unexported `m` shell function defined by build/envsetup.sh.
# `m installclean` removes stale staged APKs/images/signing artifacts without
# discarding compiled object caches (unlike `m clean`), and `m bacon` produces
# the flashable OTA zip plus its .sha256sum and partition images.
BUILD_START=$SECONDS
(
    set +u
    set -eo pipefail
    m installclean
    m -j"${JOBS}" bacon
) 2>&1 | tee "$LOG_FILE"
ELAPSED=$((SECONDS - BUILD_START))
printf 'ELAPSED=%02d:%02d:%02d\n' $((ELAPSED / 3600)) $(((ELAPSED % 3600) / 60)) $((ELAPSED % 60)) | tee -a "$LOG_FILE"

# ---------------------------------------------------------------------------
# Post-Build Signing Verification (Optional, When Private Keys Are Present)
# ---------------------------------------------------------------------------
# Use AOSP's exported $OUT rather than reassigning the reserved OUT_DIR variable.
PRODUCT_OUT="${OUT:-${TREE}/out/target/product/veux}"

# check_keys.py ships with LineageOS's lineage/scripts/lineage-priv-template.
# It flags any APK/APEX not signed with vendor/lineage-priv/keys (note: a few
# vendor prebuilts like com.android.apex.cts.shim are expected to be flagged).
if [[ -f "${KEYS_DIR}/check_keys.py" ]]; then
    echo "==> Running signing verification (check_keys.py)..." | tee -a "$LOG_FILE"
    if ! command -v python3 >/dev/null 2>&1; then
        echo "WARNING: python3 not found in PATH; skipping check_keys.py." | tee -a "$LOG_FILE"
    else
        # Ensure `java` is on PATH for check_keys.py (fall back to prebuilt JDK).
        CHECK_PATH="$PATH"
        if ! command -v java >/dev/null 2>&1; then
            shopt -s nullglob
            jdk_bins=("${TREE}"/prebuilts/jdk/jdk*/linux-x86/bin)
            shopt -u nullglob
            if [[ ${#jdk_bins[@]} -gt 0 ]]; then
                LATEST_JDK_BIN="$(printf '%s\n' "${jdk_bins[@]}" | sort -V | tail -n 1)"
                CHECK_PATH="${LATEST_JDK_BIN}:${PATH}"
            fi
        fi

        if ! (cd "$KEYS_DIR" && PATH="$CHECK_PATH" python3 check_keys.py "$PRODUCT_OUT") 2>&1 | tee -a "$LOG_FILE"; then
            echo "ERROR: check_keys.py exited non-zero — inspect the output above and ${LOG_FILE}." >&2
            exit 1
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Summary of Built Artifacts
# ---------------------------------------------------------------------------
# Use nullglob so an unexpectedly missing file prints a clear warning instead of
# failing the script after a successful build.
echo ""
echo "==> Build finished. Artifacts in ${PRODUCT_OUT}:"

shopt -s nullglob
zips=("${PRODUCT_OUT}"/lineage-24.0-*-UNOFFICIAL-veux.zip)
sums=("${PRODUCT_OUT}"/lineage-24.0-*-UNOFFICIAL-veux.zip.sha256sum)
shopt -u nullglob

if [[ ${#zips[@]} -gt 0 ]]; then
    echo "  OTA zip(s) (newest first):"
    ls -lht "${zips[@]}"
else
    echo "  WARNING: No lineage-24.0-*-UNOFFICIAL-veux.zip found in ${PRODUCT_OUT}" >&2
fi

if [[ ${#sums[@]} -gt 0 ]]; then
    ls -lht "${sums[@]}"
fi

echo "  Fastboot / recovery images:"
for img in boot.img vendor_boot.img dtbo.img vbmeta.img vbmeta_system.img; do
    if [[ -f "${PRODUCT_OUT}/${img}" ]]; then
        ls -lh "${PRODUCT_OUT}/${img}"
    else
        echo "  WARNING: Missing image ${PRODUCT_OUT}/${img}" >&2
    fi
done
