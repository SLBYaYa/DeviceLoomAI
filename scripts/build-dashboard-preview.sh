#!/bin/bash
# Build only the dashboard's local video/input helper. No .app or simulator restart.
set -euo pipefail
cd "$(dirname "$0")/.."
out="${DEVICELOOM_BUILD_DIR:-build}/dashboard"
mkdir -p "$out"
tmp=$(mktemp -d "$out/tmp.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
target="$(uname -m)-apple-macosx14.0"
xcrun --sdk iphonesimulator clang -mios-simulator-version-min=15.0 -O2 -fobjc-arc -framework Foundation -framework IOKit \
    src/vendor/agent-device/Fold.m -o "$tmp/panels"
for unit in Shim TouchChannel AndroidVideo; do
    flags=-fobjc-arc
    if [[ "$unit" == Shim ]]; then flags=-fno-objc-arc; fi
    xcrun --sdk macosx clang -target "$target" -O2 "$flags" -c "src/$unit.m" -o "$tmp/$unit.o"
done
xcrun --sdk macosx swiftc -target "$target" -parse-as-library -O -import-objc-header src/TouchChannel.h \
    src/dashboard/Preview.swift src/IssueAnnotation.swift src/SimulatorFramebuffer.swift src/SimulatorPanel.swift src/DeviceTools.swift src/AppLanguage.swift \
    src/AndroidFramedPreview.swift src/AndroidTouchStream.swift src/WiredIPhone.swift "$tmp"/*.o -o "$tmp/preview" \
    -framework Cocoa -framework IOSurface -framework VideoToolbox -framework CoreMedia -framework CoreVideo
mv -f "$tmp/panels" "$out/panels"
mv -f "$tmp/preview" "$out/preview"
