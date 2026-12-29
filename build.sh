#!/bin/bash
set -e
cd "$(dirname "$0")"
build_dir="${DEVICELOOM_BUILD_DIR:-build}"
version="${DEVICELOOM_BUILD_VERSION#v}"
if [ -n "$version" ] && [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "DEVICELOOM_BUILD_VERSION must be a version such as v0.1.0." >&2
    exit 1
fi
bundle="$build_dir/DeviceLoomAI.app"
contents="$bundle/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
mkdir -p "$contents/Resources/NetworkCapture"
cp agent/web/capture/* "$contents/Resources/NetworkCapture/"
cp agent/web/language.js "$contents/Resources/NetworkCapture/"
cp assets/Localizable.json "$contents/Resources/"
mkdir -p "$contents/Resources/CaptureEngine"
cp agent/{capture_service,capture_workspace,capture_rules,capture_tls,device_backend,devices,network_capture,issue_annotations,fold_device}.py \
    "$contents/Resources/CaptureEngine/"

icon_work=$(mktemp -d)
trap 'rm -rf "$icon_work"' EXIT
icon_set="$icon_work/DeviceLoomAI.iconset"
mkdir "$icon_set"
icon_source="assets/DeviceLoomAI.png"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$icon_source" --out "$icon_set/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size * 2))" "$((size * 2))" "$icon_source" --out "$icon_set/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icon_set" -o "$contents/Resources/DeviceLoomAI.icns"

xcrun --sdk iphonesimulator clang -mios-simulator-version-min=15.0 -O2 -fobjc-arc -framework Foundation -framework IOKit \
    src/vendor/agent-device/Fold.m -o "$contents/Resources/simgrid-fold"
cp src/vendor/agent-device/LICENSE "$contents/Resources/agent-device-LICENSE"
scrcpy_server="src/vendor/scrcpy/scrcpy-server-v5.0.1"
printf '%s  %s\n' 764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536 "$scrcpy_server" |
    shasum -a 256 -c >/dev/null
cp "$scrcpy_server" "$contents/Resources/"
cp src/vendor/scrcpy/LICENSE "$contents/Resources/scrcpy-LICENSE"
# Match LSMinimumSystemVersion even when building on a newer macOS SDK.
mac_target="$(uname -m)-apple-macosx14.0"
xcrun --sdk macosx clang -target "$mac_target" -O2 -fno-objc-arc -c src/Shim.m -o "$build_dir/Shim.o"
xcrun --sdk macosx clang -target "$mac_target" -O2 -fobjc-arc -c src/TouchChannel.m -o "$build_dir/TouchChannel.o"
xcrun --sdk macosx clang -target "$mac_target" -O2 -fobjc-arc src/DuoInput.m "$build_dir/Shim.o" "$build_dir/TouchChannel.o" -framework Cocoa -framework IOSurface \
    -o "$contents/Resources/simgrid-duo-input"
xcrun --sdk macosx clang -target "$mac_target" -O2 -fobjc-arc -c src/AndroidVideo.m -o "$build_dir/AndroidVideo.o"
xcrun --sdk macosx swiftc -target "$mac_target" -parse-as-library -import-objc-header src/TouchChannel.h -O -o "$contents/MacOS/DeviceLoomAI" src/*.swift \
    "$build_dir/Shim.o" "$build_dir/TouchChannel.o" "$build_dir/AndroidVideo.o" \
    -framework Cocoa -framework IOSurface -framework VideoToolbox -framework CoreMedia -framework CoreVideo
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>DeviceLoomAI</string>
<key>CFBundleIdentifier</key><string>run.local.simgrid</string>
<key>CFBundleName</key><string>DeviceLoomAI</string>
<key>CFBundleDisplayName</key><string>DeviceLoomAI</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleIconFile</key><string>DeviceLoomAI.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>DeviceLoomManagedAndroidProfiles</key><array><string>phone</string><string>tablet</string><string>fold</string></array>
<key>DeviceLoomManagedAndroidModes</key><array><string>low-memory</string><string>balanced</string><string>performance</string><string>minimal</string></array>
<key>CFBundleURLTypes</key><array><dict>
<key>CFBundleURLName</key><string>run.local.simgrid.android</string>
<key>CFBundleURLSchemes</key><array><string>deviceloomai</string></array>
</dict></array>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSCameraUsageDescription</key><string>DeviceLoomAI receives screen video from an iPhone or iPad connected by USB.</string>
</dict></plist>
PLIST
source_commit=""
release_tag=""
if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" = true ] && [ -z "$(git rev-parse --show-prefix)" ]; then
    source_commit=$(git rev-parse --verify HEAD)
    release_tag=$(git describe --tags --match 'v[0-9]*' --abbrev=0 HEAD 2>/dev/null || true)
elif [ -f .source-revision ]; then
    source_commit=$(sed -n '1p' .source-revision)
    release_tag=$(sed -nE '2s/-[0-9]+-g[0-9a-f]+$//;2p' .source-revision)
fi
if [ -n "$version" ]; then
    release_tag="v$version"
    /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $version" "$contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string 1" "$contents/Info.plist"
fi
# Release builds must work without a checkout, Homebrew or a Python installation.
if [ -n "$version" ] || [ "${DEVICELOOM_BUNDLE_RUNTIME:-}" = 1 ]; then
    DEVICELOOM_BUILD_DIR="$build_dir" ./scripts/build-dashboard-preview.sh
    DEVICELOOM_BUILD_DIR="$build_dir" ./scripts/bundle-runtime.sh "$contents/Resources"
else
    rm -rf "$contents/Resources/Runtime"
    if [ "${DEVICELOOM_LOCAL_INSTALL:-}" = 1 ]; then
        /usr/libexec/PlistBuddy -c "Add :DeviceLoomProjectRoot string $(pwd -P)" "$contents/Info.plist"
    fi
fi
if [[ "$source_commit" =~ ^[0-9a-f]{40}$ ]]; then
    /usr/libexec/PlistBuddy -c "Add :DeviceLoomSourceCommit string $source_commit" "$contents/Info.plist"
fi
if [[ "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    /usr/libexec/PlistBuddy -c "Add :DeviceLoomReleaseTag string $release_tag" "$contents/Info.plist"
fi
codesign --force --sign - "$bundle"
codesign --verify "$bundle"
echo "built: $bundle"
