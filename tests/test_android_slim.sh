#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

cat > "$scratch/avdslim" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$DEVICELOOM_SLIM_CALLS"
if [[ "$1" == version ]]; then echo "avdslim version v$DEVICELOOM_SLIM_VERSION"; fi
MOCK
chmod +x "$scratch/avdslim"

cat > "$scratch/main.swift" <<'SWIFT'
import Foundation

let emulator = AndroidDevice(serial: "emulator-5560", name: "QA AVD")
let phone = AndroidDevice(serial: "USB-ANDROID-PHONE", name: "QA Phone")
precondition(emulator.supportsResourceTuning && !phone.supportsResourceTuning)
let version = ProcessInfo.processInfo.environment["DEVICELOOM_SLIM_VERSION"]
_ = try emulator.resources(.measure)
for action in [AndroidDevice.ResourceAction.slim, .restore] {
    if version == "1.0.17" {
        do {
            _ = try emulator.resources(action)
            fatalError("A release with unsafe restore behavior was accepted")
        } catch {
            precondition(error.localizedDescription.contains("1.0.18"))
        }
    } else {
        _ = try emulator.resources(action)
    }
    do {
        _ = try phone.resources(action)
        fatalError("A physical device was accepted")
    } catch {
        precondition(error.localizedDescription == L("avdslim 仅支持 Android 模拟器。"))
    }
}
SWIFT

xcrun swiftc src/AppLanguage.swift src/DeviceTools.swift src/CaptureRuntime.swift src/AndroidDevice.swift "$scratch/main.swift" -o "$scratch/check"
export PATH="$scratch:$PATH" DEVICELOOM_SLIM_CALLS="$scratch/calls"
DEVICELOOM_SLIM_VERSION=1.0.17 "$scratch/check"
DEVICELOOM_SLIM_VERSION=1.0.18 "$scratch/check"

cat > "$scratch/expected" <<'EXPECTED'
measure emulator-5560
version
version
measure emulator-5560
version
on emulator-5560 --skip=animations,bluetooth,bglimit,sync,location,setup
version
off emulator-5560
EXPECTED
diff -u "$scratch/expected" "$scratch/calls"
