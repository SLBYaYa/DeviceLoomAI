#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/sim-use" <<'MOCK'
#!/bin/sh
echo "$*" >> "$SIMGRID_TEST_CALLS"
if [ "$1" = ui ]; then
    echo '{"data":{"screen":{"width":390,"height":844}}}'
fi
MOCK
chmod +x "$scratch/sim-use"
cat > "$scratch/main.swift" <<'SWIFT'
import Cocoa
let input = DeviceTools.Input(device: "device-a")
let point = CGPoint(x: 0.5, y: 0.5)
let portrait = CGSize(width: 1170, height: 2532)
try input.prepare(pixels: portrait)
for _ in 0..<2 {
    try input.gesture(start: point, end: point, dragged: false, duration: 0.1, pixels: portrait)
}
try input.gesture(start: .zero, end: point, dragged: true, duration: 0.5,
                  pixels: CGSize(width: 2532, height: 1170))
SWIFT
xcrun swiftc src/AppLanguage.swift src/DeviceTools.swift "$scratch/main.swift" -o "$scratch/check"
export SIMGRID_TEST_CALLS="$scratch/calls"
PATH="$scratch:$PATH" "$scratch/check"
cat > "$scratch/expected" <<'EXPECTED'
ui --json --no-raw --device device-a
tap --point 195,422 --duration 0.05 --device device-a
tap --point 195,422 --duration 0.05 --device device-a
ui --json --no-raw --device device-a
swipe --from 0,0 --to 422,195 --duration 0.5 --coordinate-space ui --device device-a
EXPECTED
diff -u "$scratch/expected" "$scratch/calls"
