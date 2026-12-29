#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

cat >"$scratch/inventory.json" <<'JSON'
{"result":{"devices":[
  {"hardwareProperties":{"platform":"iOS","reality":"physical","udid":"00008110-001c24580280401e"},"connectionProperties":{"transportType":"wired","tunnelState":"connected","pairingState":"paired"},"deviceProperties":{"name":"Wired QA"}},
  {"properties":{"hardware":{"platform":"iOS","reality":"physical","udid":"00008110-001C24580280401F"},"connection":{"transportType":"localNetwork","state":"connected","pairingState":"paired"}}},
  {"hardwareProperties":{"platform":"iOS","reality":"physical","udid":"00008110-001C245802804020"},"connectionProperties":{"transportType":"wired","tunnelState":"disconnected","pairingState":"paired"},"deviceProperties":{"name":"Wired QA"}},
  {"hardwareProperties":{"platform":"iOS","reality":"simulated","udid":"00008110-001C245802804021"},"connectionProperties":{"transportType":"wired","tunnelState":"connected","pairingState":"paired"}},
  {"hardwareProperties":{"platform":"iOS","reality":"physical","udid":"00008110-001C245802804022"},"connectionProperties":{"transportType":"wired","tunnelState":"connected","pairingState":"unpaired"}}
]}}
JSON
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a4ioAAAAASUVORK5CYII=' | base64 -D >"$scratch/frame.png"
cat >"$scratch/xcrun" <<'SH'
#!/bin/bash
if [ "$1" != devicectl ]; then exec /usr/bin/xcrun "$@"; fi
printf '%s\n' "$*" >> "$WIRED_QA_ROOT/calls"
shift
if [[ "$1 $2 $3" == "device orientation get" ]]; then
    [[ "$4" == --device && "$5" == 00008110-001C24580280401E ]] || exit 1
    exec cp "$WIRED_QA_ROOT/orientation.json" "${!#}"
fi
if [[ "$1 $2 $3" == "device capture screenshot" && -f "$WIRED_QA_ROOT/busy" ]]; then
    mv "$WIRED_QA_ROOT/busy" "$WIRED_QA_ROOT/retried"
    echo "A screenshot capture is already in progress. (com.apple.dt.CoreDeviceError error 25003 (0x61AB))" >&2
    exit 1
fi
source_file=
destination=
while [ "$#" -gt 0 ]; do
    case "$1" in
        --json-output) source_file=inventory.json; destination="$2"; shift ;;
        --destination) source_file=frame.png; destination="$2"; shift ;;
    esac
    shift
done
cp "$WIRED_QA_ROOT/$source_file" "$destination"
SH
chmod +x "$scratch/xcrun"

# This smoke test also runs after a release build in a separate output directory.
for unit in Shim TouchChannel AndroidVideo; do
    flags=-fobjc-arc
    if [[ "$unit" == Shim ]]; then flags=-fno-objc-arc; fi
    xcrun --sdk macosx clang "$flags" -c "src/$unit.m" -o "$scratch/$unit.o"
done
xcrun swiftc -D SIMGRID_TESTING -parse-as-library -import-objc-header src/TouchChannel.h \
    src/*.swift tests/WiredIPhoneSmoke.swift "$scratch"/*.o \
    -framework Cocoa -framework IOSurface -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
    -o "$scratch/check"
WIRED_QA_ROOT="$scratch" PATH="$scratch:$PATH" "$scratch/check" "$scratch"
