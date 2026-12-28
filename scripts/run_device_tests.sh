#!/usr/bin/env bash
# Automated hardware, HAL, SELinux, and subsystem verification suite for LineageOS 24 (veux/peux)
set -u

WANT_ROOT=0
REPORT="./test_report.txt"
for arg in "$@"; do
  case "$arg" in
    --root) WANT_ROOT=1 ;;
    *) REPORT="$arg" ;;
  esac
done

PASS=0
WARN=0
FAIL=0

log() { echo "$@" | tee -a "$REPORT"; }
pass() { PASS=$((PASS+1)); log "  [PASS] $*"; }
warn() { WARN=$((WARN+1)); log "  [WARN] $*"; }
fail() { FAIL=$((FAIL+1)); log "  [FAIL] $*"; }

: > "$REPORT"
log "=== LineageOS 24 Automated Device Verification ($(date -Iseconds)) ==="

if ! adb get-state >/dev/null 2>&1; then
  log "[ERROR] No ADB device connected. Plug in the phone with USB debugging enabled and re-run."
  exit 1
fi

# Only attempt `adb root` when explicitly opted in via --root, because LineageOS
# restarts adbd (causing a USB disconnect) when Rooted Debugging is disabled.
IS_ROOT=0
if [ "$WANT_ROOT" -eq 1 ]; then
  ROOT_OUT=$(adb root 2>&1 || true)
  timeout 15 adb wait-for-device >/dev/null 2>&1 || true
  sleep 1
  if [ "$(adb shell id -u 2>/dev/null | tr -d '\r')" = "0" ]; then
    IS_ROOT=1
    log "ADB mode: root (full dmesg & /sys/fs/bpf audit enabled)"
  else
    log "ADB mode: shell (non-root; adb root returned: $(echo "$ROOT_OUT" | tr '\r\n' ' '))"
  fi
else
  if [ "$(adb shell id -u 2>/dev/null | tr -d '\r')" = "0" ]; then
    IS_ROOT=1
    log "ADB mode: root (full dmesg & /sys/fs/bpf audit enabled)"
  else
    log "ADB mode: shell (non-root; pass --root after enabling Rooted Debugging for dmesg/bpf checks)"
  fi
fi

log ""
log "1. System, Kernel & SELinux"
VER=$(adb shell getprop ro.lineage.version | tr -d '\r')
REL=$(adb shell getprop ro.build.version.release | tr -d '\r')
if [ -z "$REL" ]; then
  log "[ERROR] Lost ADB connection (ro.build.version.release is empty). Aborting."
  exit 1
fi
KERN=$(adb shell uname -r | tr -d '\r')
ENF=$(adb shell getenforce | tr -d '\r')
BOOT=$(adb shell getprop sys.boot_completed | tr -d '\r')
BOARD=$(adb shell getprop ro.boot.board_id | tr -d '\r')
SKU=$(adb shell getprop ro.boot.product.hardware.sku | tr -d '\r')
log "   Lineage: $VER | Android: $REL | Kernel: $KERN | Board: $BOARD | SKU: $SKU"
if [ "$REL" = "17" ] && [ "$BOOT" = "1" ]; then
  pass "Android 17 booted cleanly (sys.boot_completed=1)"
else
  fail "Unexpected release ($REL) or boot_completed ($BOOT)"
fi
if [ "$ENF" = "Enforcing" ]; then
  pass "SELinux is Enforcing"
else
  warn "SELinux is $ENF"
fi

CRASHES=$(adb shell "logcat -b crash -d" | grep -cE "FATAL EXCEPTION|Fatal signal|Build fingerprint" || true)
if [ "$CRASHES" -eq 0 ]; then
  pass "Zero crashes in logcat crash buffer"
else
  warn "$CRASHES crash marker line(s) in logcat -b crash (inspect below)"
fi

log ""
log "2. Kernel eBPF GPU Memory Map (Android 17 fix check)"
if [ "$IS_ROOT" -eq 1 ]; then
  if adb shell "ls -la /sys/fs/bpf/map_gpuMem_gpu_mem_total_map" >/dev/null 2>&1; then
    pass "/sys/fs/bpf/map_gpuMem_gpu_mem_total_map exists and loaded"
  else
    fail "/sys/fs/bpf/map_gpuMem_gpu_mem_total_map missing!"
  fi
else
  warn "Skipped direct /sys/fs/bpf ls (non-root); checking dumpsys meminfo instead"
fi
if adb shell "dumpsys meminfo" | grep -qiE "Total RAM:|Used RAM:"; then
  pass "dumpsys meminfo ran cleanly without crashing system_server"
else
  fail "dumpsys meminfo failed"
fi

log ""
log "3. Display & 120Hz Refresh Rate"
DISP=$(adb shell dumpsys display)
if echo "$DISP" | grep -q "1080 x 2400"; then
  pass "Panel resolution 1080x2400 detected"
else
  warn "Expected 1080x2400 not matched in dumpsys display"
fi
if echo "$DISP" | grep -qE "fps=120(\.0)?"; then
  pass "120Hz refresh rate mode advertised"
else
  warn "120Hz mode not found in dumpsys display"
fi

log ""
log "4. Wi-Fi (Driver, Firmware & Radio Scan)"
WIFI_ST=$(adb shell cmd wifi status 2>&1 | tr -d '\r')
if echo "$WIFI_ST" | grep -qi "Wifi is enabled"; then
  pass "Wi-Fi is enabled"
  adb shell cmd wifi start-scan >/dev/null 2>&1 || true
  sleep 3
  APS=$(adb shell cmd wifi list-scan-results 2>/dev/null | tail -n +2 | wc -l)
  if [ "$APS" -gt 0 ]; then
    pass "Wi-Fi radio scan detected $APS nearby AP(s)"
  else
    warn "Wi-Fi enabled but scan returned 0 APs (may need location enabled or retry)"
  fi
else
  warn "Wi-Fi currently disabled ($WIFI_ST)"
fi

log ""
log "5. Bluetooth"
BT=$(adb shell dumpsys bluetooth_manager 2>/dev/null)
if echo "$BT" | grep -qiE "state: ON|enabled: true"; then
  ADDR=$(echo "$BT" | grep -m1 "address:" | tr -d '\r' | xargs)
  pass "Bluetooth ON ($ADDR)"
else
  warn "Bluetooth currently off or initializing"
fi

log ""
log "6. NFC (NXP PN557)"
NFC=$(adb shell dumpsys nfc 2>/dev/null)
if echo "$NFC" | grep -qiE "mState=on|State: ON"; then
  pass "NFC active and initialized"
elif echo "$NFC" | grep -qi "mState=off"; then
  warn "NFC HAL loaded (state=off)"
else
  fail "NFC service not responding as expected"
fi

log ""
log "7. Modem / Baseband / RIL (No SIM required)"
BB=$(adb shell getprop gsm.version.baseband | tr -d '\r')
RIL=$(adb shell getprop gsm.version.ril-impl | tr -d '\r')
QCRIL=$(adb shell "ps -A | grep -c qcrilNrd" 2>/dev/null | tr -d '\r')
QCRIL="${QCRIL:-0}"
if [ -n "$BB" ] && [ "$QCRIL" -ge 1 ]; then
  pass "Baseband loaded ($BB) | RIL: $RIL | qcrilNrd instances: $QCRIL"
else
  fail "Baseband ($BB) or qcrilNrd ($QCRIL) missing"
fi

log ""
log "8. GPS / GNSS"
if adb shell dumpsys location 2>/dev/null | grep -qiE "gps provider|GnssLocationProvider"; then
  pass "GNSS/GPS location provider registered"
else
  warn "GNSS provider not found in dumpsys location"
fi

log ""
log "9. Cameras & Flashlight (Camera2 Provider & Aperture launch)"
CAM=$(adb shell dumpsys media.camera 2>/dev/null)
NCAMS=$(echo "$CAM" | grep -oE "Number of camera devices: [0-9]+" | head -n1 | tr -d '\r')
FLASH=$(echo "$CAM" | grep -c "android.flash.info.available.*true" || true)
if [ -n "$NCAMS" ] && ! echo "$NCAMS" | grep -q ": 0$"; then
  pass "$NCAMS (flash-capable entries: $FLASH)"
else
  fail "Camera2 provider reports no cameras ($NCAMS)"
fi

if adb shell pm path org.lineageos.aperture >/dev/null 2>&1; then
  BEFORE_CAM_CRASH=$(adb shell "logcat -b crash -d" | grep -c "org.lineageos.aperture" || true)
  LAUNCH_OUT=$(adb shell "monkey -p org.lineageos.aperture -c android.intent.category.LAUNCHER 1" 2>&1 | tr -d '\r')
  sleep 3
  CAM_PID=$(adb shell pidof org.lineageos.aperture 2>/dev/null | tr -d '\r' || true)
  AFTER_CAM_CRASH=$(adb shell "logcat -b crash -d" | grep -c "org.lineageos.aperture" || true)
  if [ -n "$CAM_PID" ] && [ "$AFTER_CAM_CRASH" -eq "$BEFORE_CAM_CRASH" ]; then
    pass "org.lineageos.aperture launched cleanly (pid=$CAM_PID, no new crash)"
  else
    warn "org.lineageos.aperture launch check inconclusive/failed (pid='${CAM_PID}', crashes=${BEFORE_CAM_CRASH}->${AFTER_CAM_CRASH}, out='${LAUNCH_OUT}')"
  fi
  adb shell am force-stop org.lineageos.aperture >/dev/null 2>&1 || true
else
  warn "org.lineageos.aperture package not installed"
fi

log ""
log "10. Sensors (Accel, Gyro, Compass, Light, Proximity)"
SENS=$(adb shell dumpsys sensorservice 2>/dev/null)
for s in "Accelerometer" "Gyroscope" "Magnetometer" "Light" "Proximity"; do
  if echo "$SENS" | grep -qi "$s"; then
    pass "Sensor present: $s"
  else
    warn "Sensor not matched by name: $s"
  fi
done

log ""
log "11. Fingerprint, IR Blaster & Vibrator"
if adb shell dumpsys fingerprint 2>/dev/null | grep -qiE "SensorProps|sensorId"; then
  pass "Fingerprint HAL registered"
else
  fail "Fingerprint HAL missing in dumpsys fingerprint"
fi
if adb shell dumpsys consumer_ir 2>/dev/null | grep -qiE "38000|carrier|hasIrEmitter" || adb shell "ps -A | grep -q android.hardware.ir-service.lineage"; then
  pass "Consumer IR blaster HAL running"
else
  warn "Consumer IR blaster HAL not confirmed"
fi
if adb shell dumpsys vibrator_manager 2>/dev/null | grep -qiE "Vibrator|mVibrators"; then
  pass "Vibrator HAL registered"
else
  warn "Vibrator HAL not confirmed"
fi

log ""
log "12. Audio, AudioFX, DSPVolumeSynchronizer & Hardware Codecs/DRM"
if adb shell "cat /proc/asound/cards 2>/dev/null" | grep -qi "holi"; then
  pass "Sound card registered ($(adb shell cat /proc/asound/cards | head -n1 | tr -d '\r'))"
else
  warn "Could not verify /proc/asound/cards"
fi
if adb shell pm path org.lineageos.audiofx >/dev/null 2>&1; then
  pass "Installed: org.lineageos.audiofx"
else
  warn "Package not installed: org.lineageos.audiofx"
fi
if adb shell "ps -A" | grep -q "org.lineageos.dspvolume.xiaomi"; then
  pass "Running: org.lineageos.dspvolume.xiaomi"
else
  warn "Not currently running: org.lineageos.dspvolume.xiaomi"
fi
CODECS=$(adb shell dumpsys media.player 2>/dev/null | grep -cE "c2\.qti\." || true)
if [ "$CODECS" -gt 0 ]; then
  pass "Qualcomm C2 hardware codecs registered ($CODECS matches)"
else
  warn "Could not count c2.qti codecs via media.player"
fi
if adb shell dumpsys media.drm 2>/dev/null | grep -qiE "Widevine|ClearKey"; then
  pass "Media DRM plugins loaded (Widevine/ClearKey)"
elif adb shell "ps -A" | grep -qE "android\.hardware\.drm-service\."; then
  DRM_PROCS=$(adb shell "ps -A | grep -oE 'android\.hardware\.drm-service\.[^ ]+' | sort -u | tr '\n' ' '" | tr -d '\r')
  pass "DRM HAL service(s) running ($DRM_PROCS)"
else
  warn "Media DRM plugins/HALs not detected"
fi

log ""
log "13. Battery & Charging"
BATT=$(adb shell dumpsys battery 2>/dev/null | tr -d '\r')
LVL=$(echo "$BATT" | grep "level:" | xargs)
TEMP=$(echo "$BATT" | grep "temperature:" | xargs)
VOLT=$(echo "$BATT" | grep -m1 "voltage:" | xargs)
if [ -n "$LVL" ]; then
  pass "Battery telemetry active ($LVL, $TEMP, $VOLT)"
else
  fail "Battery telemetry missing"
fi

log ""
log "14. Restarting Services & SELinux AVC Denials"
RESTARTING=$(adb shell "getprop | grep '\[init\.svc\.' | grep restarting" | tr -d '\r')
if [ -z "$RESTARTING" ]; then
  pass "Zero stuck/restarting init services"
else
  fail "Services stuck restarting: $RESTARTING"
fi
if [ "$IS_ROOT" -eq 1 ]; then
  AVCS=$(adb shell "dmesg | grep -c 'avc: denied'" 2>/dev/null | tr -d '\r')
  AVCS="${AVCS:-0}"
  if [ "$AVCS" -eq 0 ]; then
    pass "Zero SELinux avc: denied entries in dmesg"
  else
    warn "$AVCS SELinux avc: denied lines in dmesg (top 15 unique scontext/tcontext/tclass below):"
    adb shell "dmesg | grep 'avc: denied'" | sed -E 's/.*avc: denied \{ ([^}]+) \}.*scontext=([^ ]+) tcontext=([^ ]+) tclass=([^ ]+).*/\2 -> \3 (\4: \1)/' | sort | uniq -c | sort -rn | head -n 15 | tee -a "$REPORT"
  fi
fi

log ""
log "15. OTA Updater Overlay (UpdaterOverlayVEUX)"
if adb shell cmd overlay list org.lineageos.updater 2>/dev/null | grep -qE "\[x\] org\.lineageos\.updater\.overlay\.veux"; then
  pass "UpdaterOverlayVEUX enabled on org.lineageos.updater"
else
  warn "org.lineageos.updater.overlay.veux not listed as enabled in cmd overlay list"
fi

log ""
log "=== SUMMARY: PASS=$PASS | WARN=$WARN | FAIL=$FAIL ==="
log "Full report saved to: $REPORT"
