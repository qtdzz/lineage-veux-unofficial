# LineageOS 24.0 (`Android 17`) — Unofficial for Xiaomi `veux` / `peux`

> [!WARNING]
> **UNOFFICIAL COMMUNITY PORT** — This build is **not** affiliated with, endorsed by, or maintained by the LineageOS Project. Flash at your own risk. Always back up your data and verify SHA-256 checksums before flashing.

> [!NOTE]
> **Tooling Disclosure:** Porting, debugging, and build/test scripting for this unofficial release were developed with AI coding assistance (Google Antigravity). All builds are compiled from the public source trees linked below, every device and kernel change is inspectable in git history, and releases are tested on real `veux` hardware before publishing. As with any unofficial custom ROM, **flash at your own risk**.

## Supported Devices
| Codename | Marketing Names | SoC |
| --- | --- | --- |
| `veux` | Redmi Note 11 Pro 5G, Redmi Note 11E Pro, POCO X4 Pro 5G (Global/EEA) | Qualcomm Snapdragon 695 5G (`sm6375`) |
| `peux` | Redmi Note 11 Pro+ 5G (India), POCO X4 Pro 5G (India) | Qualcomm Snapdragon 695 5G (`sm6375`) |

All releases are **privately signed** with dedicated release keys (not AOSP `test-keys`) so future updates dirty-flash cleanly and work over the built-in Updater.

> **Upgrading from an older `test-keys` build?** Switching signing keys requires a **one-time clean install (Format Data)**. Subsequent builds from this repo update seamlessly without wiping data.

---

## Pure LineageOS Stack
- **Camera:** LineageOS **Aperture** (`org.lineageos.aperture`) — GCam ports can be installed normally without root.
- **Audio:** LineageOS **AudioFX** (`org.lineageos.audiofx`) + **DSPVolumeSynchronizer** (`org.lineageos.dspvolume.xiaomi`).
- **OTA Updater:** Built-in **Settings → System → System updates** wired to `ota/veux.json`.
- Proprietary `MiuiCamera` and `OnePlus Dolby` are intentionally omitted; upstream LineageOS 24 remains unmodified.

---

## Tested vs. Untested Status
Transparency matters — please report results for untested SKUs or features via GitHub Issues:

| Feature / Hardware | Status | Notes |
| --- | --- | --- |
| Boot & Android 17 (`CP2A.260605.016`) | Tested | Verified on `veux` (`S88006AA1`, Global/EEA `2201116SG`) |
| SELinux Enforcing | Tested | Zero `avc: denied` entries observed in `dmesg` |
| Kernel eBPF (`gpuMem.bpf` / `ftrace`) | Tested | Linux `5.4.302`, `CONFIG_FTRACE=y` + `CONFIG_TRACE_GPU_MEM=y` |
| Display (`1080×2400` @ `120 Hz`) | Tested | Verified |
| Wi-Fi & Bluetooth | Tested | Verified (Wi-Fi radio scan + BT active) |
| NFC (`pn557`, Global/EEA `veux`) | Tested | Verified |
| Fingerprint, IR Blaster, Vibrator | Tested | HALs verified |
| Sensors (Accel, Gyro, Compass, Light, Prox) | Tested | All 5 verified |
| Audio (`holi-qrdsku1-snd-card`), C2 Codecs, Battery | Tested | Verified |
| Camera2 (`7` devices), Aperture & GNSS | Tested | HALs registered; `Aperture` launches cleanly |
| OTA Updater (`UpdaterOverlayVEUX`) & MindTheGapps | Tested | Overlay enabled; private release-key build verified (`32 PASS / 0 FAIL` via `scripts/run_device_tests.sh --root`) |
| **SIM / Mobile Data / Calls / SMS / VoLTE / 5G** | **Untested** | Tested without a SIM card inserted (baseband + `qcrilNrd` confirmed loaded) |
| **`peux` SKUs & NFC-less variants** | **Untested** | SKU configs preserved from upstream; community confirmation welcome |
| **Widevine L1 / L3 Playback** | **Partial** | DRM HAL services run; streaming playback app test pending |

Automated hardware checks can be run via [`scripts/run_device_tests.sh`](scripts/run_device_tests.sh).

---

## Downloads & Checksums
Grab the full release set from [**GitHub Releases**](https://github.com/qtdzz/lineage-veux-unofficial/releases) (never committed to git history):
- `lineage-24.0-YYYYMMDD-UNOFFICIAL-veux.zip` + `.sha256sum`
- `boot.img`, `vendor_boot.img` (LineageOS Recovery + Goodix touch firmware), `dtbo.img`, `vbmeta.img`, `vbmeta_system.img`
- `images.sha256sum`

Verify before flashing:
```bash
sha256sum -c lineage-24.0-YYYYMMDD-UNOFFICIAL-veux.zip.sha256sum
sha256sum -c images.sha256sum
```

---

## Installation

### Clean Install (First Time or Switching from `test-keys` / Another ROM)
Unlocked bootloader and HyperOS / MIUI 14 (Android 13) firmware recommended.

1. Reboot to fastboot (`Vol Down + Power`) and flash images sequentially:
   ```bash
   fastboot flash boot boot.img
   fastboot flash dtbo dtbo.img
   fastboot flash vendor_boot vendor_boot.img
   fastboot reboot recovery
   ```
   *(Coming from stock HyperOS/MIUI? You can also run `fastboot flash vbmeta vbmeta.img` and `fastboot flash vbmeta_system vbmeta_system.img` before rebooting to recovery — our `vbmeta.img` has AVB `flags=3` pre-configured.)*
2. In LineageOS Recovery:
   - **FIRST:** **Factory reset → Format data/factory reset → Format data**.
     > **Virtual A/B warning:** Always format data **before** sideloading, **not** after. Formatting data after sideloading deletes the unmerged snapshot update and reverts to the previous A/B slot.
   - **Apply update → Apply from ADB**, then:
     ```bash
     adb sideload lineage-24.0-YYYYMMDD-UNOFFICIAL-veux.zip
     ```
   - Select **Yes** when prompted to reboot to recovery (switches A/B slot).
   - *(Optional)* **Apply update → Apply from ADB** and sideload Android 17 MindTheGapps (tap **Yes** on the expected signature prompt; ~1.13 GiB `/product` headroom is reserved via `BoardConfigReservedSize.mk`).
   - **Reboot system now**.

### Updating (Dirty Flash or OTA)
- **OTA (Recommended):** Go to **Settings → System → System updates** — powered by `https://raw.githubusercontent.com/qtdzz/lineage-veux-unofficial/main/ota/{device}.json`.
- **Manual Dirty Sideload:** Boot to LineageOS Recovery → **Apply update → Apply from ADB** → `adb sideload lineage-24.0-YYYYMMDD-UNOFFICIAL-veux.zip`. *(If you use GApps, select **Yes** when prompted to reboot to recovery to switch to the updated A/B slot, then re-sideload MindTheGapps before booting system.)*

---

## Building from Source
1. Initialize LineageOS 24 (`lineage-24.0`) in a Linux build environment with Android build dependencies:
   ```bash
   mkdir -p ~/lineage-24 && cd ~/lineage-24
   repo init -u https://github.com/LineageOS/android.git -b lineage-24.0 --git-lfs
   ```
2. *(Optional, for signed releases)* Place your private signing keys in `~/lineage-24/vendor/lineage-priv/keys`. **Never commit or share private keys.**
3. Clone this repo and run the build helper (`--sync` installs `veux.xml` into `.repo/local_manifests/` and runs `repo sync` automatically):
   ```bash
   git clone https://github.com/qtdzz/lineage-veux-unofficial.git
   cd lineage-veux-unofficial
   ./scripts/build.sh --sync --jobs 12
   ```
   *(Pass `--tree /path/to/lineage-24` if your tree isn't at `~/lineage-24`. The script exports `SOONG_INCREMENTAL_ANALYSIS=false` to avoid Android 17 `soong_build` OOMs on systems with less than 64 GiB RAM.)*
4. Publish the GitHub Release (all 8 assets) and open the signed `ota/veux.json` PR (requires [GitHub CLI](https://cli.github.com/) `gh auth login` and configured git commit signing; add `--dry-run` to preview first):
   ```bash
   ./scripts/publish_release.sh --tag YYYYMMDD --out-dir /path/to/out --dry-run
   ./scripts/publish_release.sh --tag YYYYMMDD --out-dir /path/to/out
   ```
   *(Or update `ota/veux.json` manually without `gh`:)*
   ```bash
   python3 ./scripts/generate_ota_json.py \
       /path/to/lineage-24.0-YYYYMMDD-UNOFFICIAL-veux.zip \
       --tag YYYYMMDD \
       --output ota/veux.json
   ```

---

## Credits & GPLv2 Source Compliance
| Component | Source |
| --- | --- |
| Device tree fork (`lineage-24.0`) | [`qtdzz/android_device_xiaomi_veux`](https://github.com/qtdzz/android_device_xiaomi_veux) |
| Kernel fork (`lineage-24.0`, GPLv2) | [`qtdzz/android_kernel_xiaomi_sm6375`](https://github.com/qtdzz/android_kernel_xiaomi_sm6375) |
| Upstream device tree (`seventeen`) | [`Karan-Frost/device_xiaomi_veux`](https://github.com/Karan-Frost/device_xiaomi_veux) (VoltageOS) |
| Vendor blobs (`seventeen`) | [`Karan-Frost/vendor_xiaomi_veux`](https://github.com/Karan-Frost/vendor_xiaomi_veux) |
| Upstream kernel (`main`, Linux `5.4.302`) | [`frost-testzone/kernel_xiaomi_sm6375`](https://github.com/frost-testzone/kernel_xiaomi_sm6375) |
| Xiaomi hardware HALs (`lineage-24.0`) | [`LineageOS/android_hardware_xiaomi`](https://github.com/LineageOS/android_hardware_xiaomi) |
| `DSPVolumeSynchronizer` | [`PixelOS-AOSP/hardware_xiaomi`](https://github.com/PixelOS-AOSP/hardware_xiaomi) (Apache-2.0) |
| ROM Base | [The LineageOS Project](https://lineageos.org/) |
