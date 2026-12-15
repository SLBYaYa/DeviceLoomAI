#!/bin/bash
set -e
cd "$(dirname "$0")"
bundle="build/DeviceLoomAI.app"
contents="$bundle/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
mkdir -p "$contents/Resources/NetworkCapture"
cp agent/web/capture/* "$contents/Resources/NetworkCapture/"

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
xcrun --sdk macosx clang -O2 -fno-objc-arc -c src/Shim.m -o build/Shim.o
xcrun --sdk macosx clang -O2 -fobjc-arc -c src/TouchChannel.m -o build/TouchChannel.o
xcrun --sdk macosx clang -O2 -fobjc-arc src/DuoInput.m build/Shim.o build/TouchChannel.o -framework Cocoa -framework IOSurface \
    -o "$contents/Resources/simgrid-duo-input"
xcrun --sdk macosx clang -O2 -fobjc-arc -c src/AndroidVideo.m -o build/AndroidVideo.o
xcrun --sdk macosx swiftc -parse-as-library -import-objc-header src/TouchChannel.h -O -o "$contents/MacOS/DeviceLoomAI" src/*.swift build/Shim.o build/TouchChannel.o build/AndroidVideo.o \
    -framework Cocoa -framework IOSurface -framework VideoToolbox -framework CoreMedia -framework CoreVideo
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>DeviceLoomAI</string>
<key>CFBundleIdentifier</key><string>run.local.simgrid</string>
<key>CFBundleName</key><string>DeviceLoomAI</string>
<key>CFBundleDisplayName</key><string>DeviceLoomAI</string>
<key>CFBundleIconFile</key><string>DeviceLoomAI.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSCameraUsageDescription</key><string>用于接收通过 USB 连接的 iPhone 或 iPad 屏幕视频。</string>
</dict></plist>
PLIST
codesign --force --sign - "$bundle"
codesign --verify "$bundle"
echo "built: $bundle"
