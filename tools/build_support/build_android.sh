#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" -ne 2 ]]; then
  echo "Usage: $0 <Godot preset> <output filename>" >&2
  exit 1
fi

TOOL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd "$TOOL_DIR/../.." && pwd)"
cd "$SCRIPT_DIR"
# shellcheck source=native_xr_versions.sh
source "$TOOL_DIR/native_xr_versions.sh"
# shellcheck source=app_version.sh
source "$TOOL_DIR/app_version.sh"
# shellcheck source=meta_toolkit.sh
source "$TOOL_DIR/meta_toolkit.sh"

PRESET="$1"
OUTPUT="$2"
USE_STOCK_LITERT="${NIGHTFALL_USE_STOCK_LITERT:-0}"
INSTALL="${NIGHTFALL_INSTALL:-0}"
BUILD_KIND="${NIGHTFALL_BUILD_KIND:-debug}"
STORE="${NIGHTFALL_STORE:-0}"
if [ "$STORE" = "1" ] && [ "$BUILD_KIND" != "release" ]; then
  echo "Error: store builds must be release builds" >&2
  exit 1
fi
nightfall_resolve_version "$BUILD_KIND" "$SCRIPT_DIR"
echo "Version $NIGHTFALL_VERSION_NAME (code $NIGHTFALL_VERSION_CODE)"
GODOT="${NIGHTFALL_GODOT_EDITOR:?Set NIGHTFALL_GODOT_EDITOR to a Godot 4.7 executable}"
JAVA_HOME="${NIGHTFALL_JAVA_HOME:-${JAVA_HOME:-/home/linuxbrew/.linuxbrew/opt/openjdk@17}}"
GODOT_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}/godot"
GODOT_TEMPLATE_DIR="${NIGHTFALL_GODOT_TEMPLATE_DIR:-$GODOT_DATA_HOME/export_templates/$NIGHTFALL_GODOT_TEMPLATE_VERSION}"
TEMPLATES="${NIGHTFALL_ANDROID_SOURCE_TEMPLATE:-$GODOT_TEMPLATE_DIR/android_source.zip}"
CONFIG="$SCRIPT_DIR/export_presets.cfg"
CONFIG_BACKUP="$SCRIPT_DIR/export_presets.cfg.bak"

# The Godot export packages the prebuilt streaming GDExtension. Refuse to
# silently ship an older binary when its native sources changed; otherwise new
# methods can appear in GDScript while being absent from the installed .so.
STREAM_VARIANT="debug"
if [ "$PRESET" = "NightfallRelease" ]; then
  STREAM_VARIANT="release"
fi
STREAM_LIBRARY="$SCRIPT_DIR/addons/nightfall-stream/bin/android/libnightfall-stream.android.template_${STREAM_VARIANT}.arm64.so"
STREAM_DESCRIPTOR="$SCRIPT_DIR/addons/nightfall-stream/bin/nightfall-stream.gdextension"
META_VENDOR_ROOT="$SCRIPT_DIR/addons/godotopenxrvendors"
META_VENDOR_AAR="$META_VENDOR_ROOT/.bin/android/$STREAM_VARIANT/godotopenxr-meta-$STREAM_VARIANT.aar"
META_VENDOR_LIBRARY="$META_VENDOR_ROOT/.bin/android/template_${STREAM_VARIANT}/arm64/libgodotopenxrvendors.so"
if [ ! -f "$META_VENDOR_ROOT/plugin.gdextension" ] || [ ! -f "$META_VENDOR_AAR" ] || [ ! -f "$META_VENDOR_LIBRARY" ]; then
  echo "Error: GodotOpenXRVendors Meta plugin is incomplete at $META_VENDOR_ROOT" >&2
  echo "Install the plugin as described in BUILD.md before exporting an Android APK." >&2
  exit 1
fi
if [ ! -f "$STREAM_DESCRIPTOR" ]; then
  echo "Error: Android streaming GDExtension descriptor not found at $STREAM_DESCRIPTOR"
  exit 1
fi
if [ ! -f "$STREAM_LIBRARY" ]; then
  echo "Error: Android streaming GDExtension not found at $STREAM_LIBRARY"
  echo "Build it first using the Android instructions in BUILD.md."
  exit 1
fi
STREAM_SOURCE_NEWER="$(find \
  "$SCRIPT_DIR/addons/nightfall-stream/src" \
  "$SCRIPT_DIR/addons/nightfall-stream/CMakeLists.txt" \
  -type f -newer "$STREAM_LIBRARY" -print -quit)"
if [ -n "$STREAM_SOURCE_NEWER" ]; then
  echo "Error: Android streaming GDExtension is stale (newer source: $STREAM_SOURCE_NEWER)"
  echo "Rebuild the $STREAM_VARIANT streaming GDExtension using BUILD.md, then retry."
  exit 1
fi

# Build the Android OpenXR composition provider before export. It is kept as
# a separate GDExtension because the generic vcpkg godot-cpp API omits the
# OpenXR module classes it derives from. Linux keeps using the legacy Godot
# composition-layer path and must not require the Android NDK.
NATIVE_XR_TARGET="debug"
if [ "$PRESET" = "NightfallRelease" ]; then
  NATIVE_XR_TARGET="release"
fi
PCVR_ALVR="${NIGHTFALL_PCVR_ALVR:-OFF}"
if [ "$PCVR_ALVR" = "ON" ]; then
  if [ "$BUILD_KIND" != "dev" ]; then
    echo "Error: the PCVR bridge is restricted to optimized DEV builds" >&2
    exit 1
  fi
  (cd "$SCRIPT_DIR/.build-cache/meteor-xr/artifacts/20.14.1/android-arm64" && sha256sum -c SHA256SUMS)
fi
NIGHTFALL_PCVR_ALVR="$PCVR_ALVR" bash "$SCRIPT_DIR/extensions/nightfall-xr/build_android.sh" "$NATIVE_XR_TARGET"

NATIVE_XR_CACHE="${NIGHTFALL_NATIVE_XR_CACHE:-$SCRIPT_DIR/.build-cache/native-xr}"
PATCHED_GODOT_RUNTIME="${NIGHTFALL_GODOT_ANDROID_RUNTIME:-$NATIVE_XR_CACHE/templates/$NIGHTFALL_GODOT_TEMPLATE_VERSION/android_${NATIVE_XR_TARGET}_arm64.so}"
if [ ! -f "$PATCHED_GODOT_RUNTIME" ]; then
  echo "Error: patched Godot Android runtime not found at $PATCHED_GODOT_RUNTIME"
  echo "Run tools/build_support/bootstrap_native_xr.sh first."
  exit 1
fi
if ! nightfall_validate_runtime_build "$SCRIPT_DIR" "$PATCHED_GODOT_RUNTIME"; then
  echo "Error: patched Android runtime is stale or has no verified build stamp: $PATCHED_GODOT_RUNTIME" >&2
  echo "Rebuild it with bootstrap_native_xr.sh --android-release-only (release), or the full bootstrap (debug)." >&2
  exit 1
fi

EXTENSION_LIST="$SCRIPT_DIR/.godot/extension_list.cfg"
STORE_TOOLKIT_DEST="$SCRIPT_DIR/addons/godot_meta_toolkit"
cleanup() {
  if [ -f "$CONFIG_BACKUP" ]; then
    mv "$CONFIG_BACKUP" "$CONFIG"
    echo "Restored original $CONFIG"
  fi
  if [ "$STORE" = "1" ]; then
    rm -rf "$STORE_TOOLKIT_DEST"
    [ -f "$EXTENSION_LIST.bak" ] && mv "$EXTENSION_LIST.bak" "$EXTENSION_LIST"
  fi
}
trap cleanup EXIT

# Store builds only: the Meta Platform SDK for the entitlement check
# (src/store_build.gd). Copied in for this export and removed by cleanup().
if [ "$STORE" = "1" ]; then
  nightfall_meta_toolkit_fetch "$SCRIPT_DIR"
  if [ -e "$STORE_TOOLKIT_DEST" ]; then
    echo "Error: $STORE_TOOLKIT_DEST already exists; store builds copy it in themselves" >&2
    exit 1
  fi
  cp -r "$NIGHTFALL_META_TOOLKIT_ADDON" "$STORE_TOOLKIT_DEST"
  cp "$EXTENSION_LIST" "$EXTENSION_LIST.bak"
  echo "res://addons/godot_meta_toolkit/toolkit.gdextension" >> "$EXTENSION_LIST"
fi

# The presets are patched for this export only (version, and the keystore for
# release-signed builds); cleanup() restores the committed file.
cp "$CONFIG" "$CONFIG_BACKUP"
# Headless export must not probe a second Linux ADB server in WSL. Change this
# only after backing up the presets, so cleanup restores the runnable flags.
sed -i 's/^runnable=true$/runnable=false/' "$CONFIG"
sed -i \
  -e "s|^version/code=.*|version/code=$NIGHTFALL_VERSION_CODE|" \
  -e "s|^version/name=.*|version/name=\"$NIGHTFALL_VERSION_NAME\"|" \
  "$CONFIG"

# Explicit export feature: release-signed DEV APKs are not debug builds, and
# Android Java plugins may not yet be available during provider registration.
if [ "$BUILD_KIND" = "dev" ]; then
  sed -i 's/^custom_features=""$/custom_features="nightfall_dev"/' "$CONFIG"
fi
# Store builds (docs/plans/active/meta-horizon-store.md) check the Meta
# entitlement at start-up; see src/store_build.gd.
if [ "$STORE" = "1" ]; then
  sed -i 's/^custom_features=""$/custom_features="nightfall_store"/' "$CONFIG"
fi
if [ "$PCVR_ALVR" = "ON" ]; then
  # Upstream core acquires a low-latency WifiLock during initialization.
  sed -i -e 's/^permissions\/access_wifi_state=false$/permissions\/access_wifi_state=true/' \
    -e 's/^permissions\/wake_lock=false$/permissions\/wake_lock=true/' "$CONFIG"
fi

if [ "$PRESET" = "NightfallRelease" ]; then
  RELEASE_ENV_FILE="${NIGHTFALL_ENV_FILE:-.env}"
  if [ ! -f "$RELEASE_ENV_FILE" ]; then
    echo "Error: release env file not found at $RELEASE_ENV_FILE"
    exit 1
  fi
  source "$RELEASE_ENV_FILE"
  if [ -z "${NIGHTFALL_KEYSTORE_PATH:-}" ] || [ -z "${NIGHTFALL_KEYSTORE_USER:-}" ] || [ -z "${NIGHTFALL_KEYSTORE_PASSWORD:-}" ]; then
    echo "Error: .env missing NIGHTFALL_KEYSTORE_PATH, NIGHTFALL_KEYSTORE_USER, or NIGHTFALL_KEYSTORE_PASSWORD"
    exit 1
  fi
  sed -i \
    -e "s|\${NIGHTFALL_KEYSTORE_PATH}|${NIGHTFALL_KEYSTORE_PATH}|g" \
    -e "s|\${NIGHTFALL_KEYSTORE_USER}|${NIGHTFALL_KEYSTORE_USER}|g" \
    -e "s|\${NIGHTFALL_KEYSTORE_PASSWORD}|${NIGHTFALL_KEYSTORE_PASSWORD}|g" \
    "$CONFIG"
  echo "Patched keystore credentials into $CONFIG"
fi

rm -rf android/build
mkdir -p android/build
cd android/build
unzip -q "$TEMPLATES"
# An arbitrary-site browser must support explicitly entered HTTP addresses,
# including LAN Plex servers. Keep TLS verification and mixed-content defaults
# unchanged; this only permits HTTP, it never downgrades an HTTPS URL.
sed -i '/<application$/a\        android:usesCleartextTraffic="true"' src/main/AndroidManifest.xml
if ! grep -q 'android:usesCleartextTraffic="true"' src/main/AndroidManifest.xml; then
  echo "Error: failed to enable browser HTTP support in the exported manifest" >&2
  exit 1
fi
# Store builds aren't profileable from the shell (adb); sideload builds stay
# profileable so users can capture traces for bug reports.
if [ "$STORE" = "1" ]; then
  sed -i '/<profileable/,/\/>/ s/"true"/"false"/' src/main/AndroidManifest.xml
  if grep -A3 '<profileable' src/main/AndroidManifest.xml | grep -q '"true"'; then
    echo "Error: failed to turn off profileable in the store manifest" >&2
    exit 1
  fi
fi
sed -i '/tools:targetApi="29" \/>/a\
\
        <meta-data\
            android:name="com.oculus.trade_cpu_for_gpu_amount"\
            android:value="1" />' src/main/AndroidManifest.xml
# Godot 4.7 ships the runtime inside a prebuilt AAR. Replace its arm64 entry
# before Gradle consumes it; adding a second jniLibs copy creates duplicates.
#
# libpyrowave-shared.so rides along the same way (docs/plans/active/
# pyrowave-codec.md) - it's a runtime dependency of libnightfall-stream.so
# (a real NEEDED entry, not dlopen'd), but has no [libraries]/[dependencies]
# entry of its own in nightfall-stream.gdextension, so Godot's own export
# never places it. This is the only mechanism in this script that actually
# lands an arbitrary extra .so in the APK's lib/arm64-v8a/, same as
# libgodot_android.so above.
GODOT_AAR="libs/$NATIVE_XR_TARGET/godot-lib.template_${NATIVE_XR_TARGET}.aar"
bash "$SCRIPT_DIR/extensions/browser-adblock/build_android.sh"
BLOCKER_LIBRARY="$SCRIPT_DIR/extensions/browser-adblock/target/aarch64-linux-android/release/libnightfall_browser_adblock.so"
PYROWAVE_LIBRARY="$SCRIPT_DIR/addons/nightfall-stream/bin/android/libpyrowave-shared.so"
if [ ! -f "$PYROWAVE_LIBRARY" ]; then
  echo "Error: PyroWave shared library not found at $PYROWAVE_LIBRARY"
  echo "Rebuild the $STREAM_VARIANT streaming GDExtension (its CMake build deploys this alongside libnightfall-stream.so)."
  exit 1
fi
if [ -f "$GODOT_AAR" ]; then
  mkdir -p aar_extract/jni/arm64-v8a
  cp "$PATCHED_GODOT_RUNTIME" aar_extract/jni/arm64-v8a/libgodot_android.so
  cp "$PYROWAVE_LIBRARY" aar_extract/jni/arm64-v8a/libpyrowave-shared.so
  cp "$BLOCKER_LIBRARY" aar_extract/jni/arm64-v8a/libnightfall_browser_adblock.so
  (cd aar_extract && zip -q -u "../$GODOT_AAR" jni/arm64-v8a/libgodot_android.so jni/arm64-v8a/libpyrowave-shared.so jni/arm64-v8a/libnightfall_browser_adblock.so)
elif [ -d aar_extract/jni/arm64-v8a ]; then
  cp "$PATCHED_GODOT_RUNTIME" aar_extract/jni/arm64-v8a/libgodot_android.so
  cp "$PYROWAVE_LIBRARY" aar_extract/jni/arm64-v8a/libpyrowave-shared.so
  mkdir -p "libs/$NATIVE_XR_TARGET/arm64-v8a"
  cp "$PATCHED_GODOT_RUNTIME" "libs/$NATIVE_XR_TARGET/arm64-v8a/libgodot_android.so"
  cp "$PYROWAVE_LIBRARY" "libs/$NATIVE_XR_TARGET/arm64-v8a/libpyrowave-shared.so"
  cp "$BLOCKER_LIBRARY" "libs/$NATIVE_XR_TARGET/arm64-v8a/libnightfall_browser_adblock.so"
else
  echo "Error: Godot Android template has no known runtime location" >&2
  exit 1
fi
cd "$SCRIPT_DIR"
cp android/src/main/java/com/godot/game/GodotApp.java android/build/src/main/java/com/godot/game/GodotApp.java
cp android/src/main/java/com/godot/game/DepthEstimator.java android/build/src/main/java/com/godot/game/DepthEstimator.java
cp android/src/main/java/com/godot/game/DepthProfileRunner.java android/build/src/main/java/com/godot/game/DepthProfileRunner.java
cp android/src/main/java/com/godot/game/DiagnosticLog.java android/build/src/main/java/com/godot/game/DiagnosticLog.java
cp android/src/main/java/com/godot/game/UsbLinkManager.java android/build/src/main/java/com/godot/game/UsbLinkManager.java
cp android/src/main/java/com/godot/game/GamepadInfo.java android/build/src/main/java/com/godot/game/GamepadInfo.java
cp android/src/main/java/com/godot/game/AudioOutput.java android/build/src/main/java/com/godot/game/AudioOutput.java
cp android/src/main/java/com/godot/game/BrowserCapabilities.java android/build/src/main/java/com/godot/game/BrowserCapabilities.java
cp android/src/main/java/com/godot/game/BrowserPrototype.java android/build/src/main/java/com/godot/game/BrowserPrototype.java
cp android/src/main/java/com/godot/game/DisplayPacer.java android/build/src/main/java/com/godot/game/DisplayPacer.java
cp android/src/main/java/com/godot/game/BrowserClipboard.java android/build/src/main/java/com/godot/game/BrowserClipboard.java
cp android/src/main/java/com/godot/game/RoomImport.java android/build/src/main/java/com/godot/game/RoomImport.java
cp android/src/main/java/com/godot/game/BrowserNavigation.java android/build/src/main/java/com/godot/game/BrowserNavigation.java
cp android/src/main/java/com/godot/game/BrowserPageTabs.java android/build/src/main/java/com/godot/game/BrowserPageTabs.java
cp android/src/main/java/com/godot/game/BrowserGamepadProbe.java android/build/src/main/java/com/godot/game/BrowserGamepadProbe.java
cp android/src/main/java/com/godot/game/BrowserGamepadState.java android/build/src/main/java/com/godot/game/BrowserGamepadState.java
cp android/src/main/java/com/godot/game/BrowserPhysicalGamepad.java android/build/src/main/java/com/godot/game/BrowserPhysicalGamepad.java
cp android/src/main/java/com/godot/game/BrowserGamepadScript.java android/build/src/main/java/com/godot/game/BrowserGamepadScript.java
cp android/src/main/java/com/godot/game/BrowserBookmarks.java android/build/src/main/java/com/godot/game/BrowserBookmarks.java
cp android/src/main/java/com/godot/game/BrowserHistory.java android/build/src/main/java/com/godot/game/BrowserHistory.java
cp android/src/main/java/com/godot/game/BrowserAdblock.java android/build/src/main/java/com/godot/game/BrowserAdblock.java
cp android/src/main/java/com/godot/game/BrowserBlockingPolicy.java android/build/src/main/java/com/godot/game/BrowserBlockingPolicy.java
mkdir -p android/build/src/main/java/com/godot/game/diagnostics
cp android/src/main/java/com/godot/game/diagnostics/Log.java android/build/src/main/java/com/godot/game/diagnostics/Log.java
# Godot's own Android export always wipes and repopulates src/main/assets from
# scratch right before invoking gradle (EditorExportPlatformAndroid::_clear_assets_directory(),
# platform/android/export/export_plugin.cpp) - it's the directory Godot writes its own
# project pck data into, so anything staged there before export() runs is deleted
# regardless of ordering. Gradle's own asset merge (mergeDebugAssets/mergeReleaseAssets)
# supports multiple source directories per source set though, so a sibling directory
# declared via sourceSets below survives untouched and still gets merged into the APK.
# Models live in models/ (gitignored, not committed - see models/README.md
# for the full manifest and how to obtain each file), not
# android/src/main/assets/ (2026-08-24) - see the matching comment in the
# Linux depth_models block above.
bash "$SCRIPT_DIR/tools/build_support/package_android_models.sh" \
  "$SCRIPT_DIR/android/build/nightfallAssets"
LITERT_GPU_AAR="${NIGHTFALL_LITERT_GPU_AAR:-$SCRIPT_DIR/android/libs/litert-gpu-nightfall-1.4.2.aar}"
# Document-start injection is necessary: cloud-game pages may cache getGamepads
# before onPageFinished. The feature is checked against the actual provider.
sed -i '/implementation "androidx.documentfile:documentfile/a\    implementation "androidx.webkit:webkit:1.12.1"' android/build/build.gradle
if [ "$USE_STOCK_LITERT" = "1" ]; then
  echo "Using stock-priority LiteRT GPU 1.4.2"
  sed -i '/implementation "androidx.documentfile:documentfile/a\\n    implementation "com.google.ai.edge.litert:litert:1.4.2"\n    implementation "com.google.ai.edge.litert:litert-gpu:1.4.2"' android/build/build.gradle
else
  if [ ! -f "$LITERT_GPU_AAR" ]; then
    echo "Error: low-priority LiteRT GPU AAR not found at $LITERT_GPU_AAR"
    exit 1
  fi
  LITERT_GPU_AAR_SHA256="${NIGHTFALL_LITERT_GPU_AAR_SHA256_OVERRIDE:-$NIGHTFALL_LITERT_GPU_AAR_SHA256}"
  if ! echo "$LITERT_GPU_AAR_SHA256  $LITERT_GPU_AAR" | sha256sum --check --status; then
    echo "Error: checksum mismatch for $LITERT_GPU_AAR"
    exit 1
  fi
  LITERT_GPU_AAR_NAME="$(basename "$LITERT_GPU_AAR")"
  LITERT_GPU_AAR_DEST="$SCRIPT_DIR/android/libs/$LITERT_GPU_AAR_NAME"
  if [ "$LITERT_GPU_AAR" != "$LITERT_GPU_AAR_DEST" ]; then
    cp "$LITERT_GPU_AAR" "$LITERT_GPU_AAR_DEST"
  fi
  echo "Using low-priority Nightfall LiteRT GPU 1.4.2: $LITERT_GPU_AAR_NAME"
  sed -i "/implementation \"androidx.documentfile:documentfile/a\\\\n    implementation \"com.google.ai.edge.litert:litert:1.4.2\"\\n    implementation \"com.google.ai.edge.litert:litert-gpu-api:1.4.2\"\\n    implementation files(\"../libs/$LITERT_GPU_AAR_NAME\")" android/build/build.gradle
fi
sed -i "s|main.res.srcDirs += \['res'\]|main.res.srcDirs += ['res']\n        main.assets.srcDirs += ['nightfallAssets']|" android/build/build.gradle
# mmap'd via AssetManager.openFd() at runtime (DepthEstimator.java), which requires
# the entry be stored uncompressed in the APK
sed -i '/ignoreAssetsPattern/a\            noCompress "tflite"' android/build/build.gradle
if [ "$PRESET" = "NightfallDev" ]; then
  mkdir -p android/build/libs/debug
  cp "$META_VENDOR_AAR" android/build/libs/debug/
else
  mkdir -p android/build/libs/release
  cp "$META_VENDOR_AAR" android/build/libs/release/
fi
if [ "$STORE" = "1" ]; then
  cp "$STORE_TOOLKIT_DEST/.bin/android/release/godot_meta_toolkit-release.aar" android/build/libs/release/
fi

echo "Exporting $PRESET..."
if [ "$PCVR_ALVR" = "ON" ]; then
  mkdir -p android/build/libs/release/arm64-v8a
  cp .build-cache/meteor-xr/artifacts/20.14.1/android-arm64/arm64-v8a/libalvr_client_core.stripped.so \
    android/build/libs/release/arm64-v8a/libalvr_client_core.so
fi
EXPORT_FLAG="--export-debug"

if [ "$PRESET" = "NightfallRelease" ]; then
  EXPORT_FLAG="--export-release"
fi

JAVA_HOME="$JAVA_HOME" "$GODOT" --headless --path "$SCRIPT_DIR" $EXPORT_FLAG "$PRESET" "$SCRIPT_DIR/$OUTPUT" 2>&1

if [ ! -f "$OUTPUT" ]; then
  echo "Error: $OUTPUT not created"
  exit 1
fi
if [ "$PCVR_ALVR" = "ON" ] && ! unzip -Z1 "$OUTPUT" | grep -Fx 'lib/arm64-v8a/libalvr_client_core.so' >/dev/null; then
  echo "Error: optional PCVR core was not packaged" >&2
  exit 1
fi
if ! unzip -Z1 "$OUTPUT" | grep -Fx "lib/arm64-v8a/libnightfall-stream.android.template_release.arm64.so" >/dev/null; then
  echo "Error: $OUTPUT is missing the Android streaming GDExtension library" >&2
  exit 1
fi
if ! unzip -Z1 "$OUTPUT" | grep -Fx "lib/arm64-v8a/libgodotopenxrvendors.so" >/dev/null; then
  echo "Error: $OUTPUT is missing the Meta OpenXR vendor plugin library" >&2
  exit 1
fi
if ! unzip -Z1 "$OUTPUT" | grep -Fx "lib/arm64-v8a/libpyrowave-shared.so" >/dev/null; then
  echo "Error: $OUTPUT is missing the PyroWave shared library" >&2
  exit 1
fi

# The Platform SDK is in store builds and only there.
if [ "$STORE" = "1" ]; then
  if ! unzip -Z1 "$OUTPUT" | grep -Fx "lib/arm64-v8a/libovrplatformloader.so" >/dev/null; then
    echo "Error: store build $OUTPUT is missing the Meta Platform SDK" >&2
    exit 1
  fi
elif unzip -Z1 "$OUTPUT" | grep -q "libovrplatformloader.so\|libgodot_meta_toolkit.so"; then
  echo "Error: $OUTPUT carries the Meta Platform SDK, which belongs only in store builds" >&2
  exit 1
fi

SIZE=$(ls -lh "$OUTPUT" | awk '{print $5}')
echo "Exported $OUTPUT ($SIZE)"

rm -rf "$SCRIPT_DIR/android/build"
rm -f "$SCRIPT_DIR/openxr_action_map.tres"

if [ "${INSTALL:-0}" = "1" ]; then
  bash "$SCRIPT_DIR/tools/build_support/deploy_android.sh" "$SCRIPT_DIR/$OUTPUT"
fi
