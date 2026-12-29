#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

cat > "$scratch/tool" <<'MOCK'
#!/bin/bash
tool=${0##*/}
case "$tool $*" in
    'emulator -list-avds') printf 'QA_Android\nQA_Stock\n' ;;
    'adb devices -l')
        printf 'List of devices attached\n'
        if [[ -f "$DEVICELOOM_LAUNCH_AVD" ]]; then
            printf 'emulator-5568 device model:sdk_gphone64_arm64\n'
        fi
        ;;
    'adb -s emulator-5568 emu avd name') cat "$DEVICELOOM_LAUNCH_AVD" ;;
    'adb -s emulator-5568 shell getprop sys.boot_completed') echo 1 ;;
    'avdslim version') echo 'avdslim version v1.0.18' ;;
    *)
        printf '%s %s\n' "$tool" "$*" >> "$DEVICELOOM_LAUNCH_LOG"
        if [[ "$tool $1" == "avdslim start" ]]; then
            echo "$2" > "$DEVICELOOM_LAUNCH_AVD"
        elif [[ "$tool $1" == "emulator -avd" && "$2" == DeviceLoomAI_* ]]; then
            cp "$ANDROID_AVD_HOME/$2.avd/config.ini" "$ANDROID_AVD_HOME/$2.avd/boot.ini"
            if [[ -e "$DEVICELOOM_LAUNCH_AVD.locked" ]]; then
                echo 'AVD is locked' >&2
                exit 1
            fi
            if [[ -e "$DEVICELOOM_LAUNCH_AVD.reject" && " $* " == *" -memory 1280 "* ]]; then
                echo 'Invalid RAM size. Minimum is 1536 MB.' >&2
                exit 1
            fi
            printf '%s\n' "$@" > "$ANDROID_AVD_HOME/$2.avd/emu-launch-params.txt"
            echo "$2" > "$DEVICELOOM_LAUNCH_AVD"
            sleep 3
        elif [[ "$tool $1" == "emulator -avd" ]]; then
            echo "$2" > "$DEVICELOOM_LAUNCH_AVD"
            sleep 3
        fi
        ;;
esac
MOCK
chmod +x "$scratch/tool"
for name in simslim avdslim emulator adb xcrun; do ln -s tool "$scratch/$name"; done
mkdir -p "$scratch/sdk/"{platform-tools,emulator,system-images/android-36/google_apis/{arm64-v8a,x86_64}}
ln -s "$scratch/adb" "$scratch/sdk/platform-tools/adb"
ln -s "$scratch/emulator" "$scratch/sdk/emulator/emulator"
touch "$scratch/sdk/system-images/android-36/google_apis/"{arm64-v8a,x86_64}/system.img

cat > "$scratch/main.swift" <<'SWIFT'
import Foundation

let id = "B691E63D-CAB5-445F-95AA-C7A62E823ED9"
try DeviceTools.bootIOSSimulator(id)
try DeviceTools.bootIOSSimulator(id, slim: false)
let names = try AndroidDevice.installedAVDs()
precondition(names == ["QA_Android", "QA_Stock"])
try AndroidDevice.bootAVD(names[0])
do {
    try AndroidDevice.bootAVD(names[0])
    fatalError("A running AVD was started a second time")
} catch {
    precondition(error.localizedDescription == L("\(names[0]) 已经启动。可从设备卡片管理内存与服务。"))
}
let marker = ProcessInfo.processInfo.environment["DEVICELOOM_LAUNCH_AVD"]!
try FileManager.default.removeItem(atPath: marker)
try AndroidDevice.bootAVD(names[1], slim: false)
try AndroidDevice(serial: "emulator-5568", name: "QA_Stock").shutdown()
do {
    try AndroidDevice(serial: "physical-usb", name: "Phone").shutdown()
    fatalError("A physical Android phone was allowed to shut down")
} catch {
    precondition(error.localizedDescription == L("关机操作仅适用于 Android 模拟器。"))
}
try FileManager.default.removeItem(atPath: marker)
func request(_ path: String) -> ManagedAndroid.Request? {
    ManagedAndroid.Request(url: URL(string: "deviceloomai://android/" + path)!)
}
precondition(request("setup")?.profile == .phone)
precondition(request("setup")?.mode == .lowMemory)
precondition(request("setup?mode=minimal")?.mode == .minimal)
precondition(request("setup?profile=fold&mode=balanced")?.mode == .balanced)
precondition(request("setup?mode=performance&profile=tablet")?.mode == .performance)
precondition(request("setup?mode=power") == nil)
precondition(request("setup?mode=balanced&mode=performance") == nil)
precondition(request("show?mode=balanced") == nil)
precondition(request("show?profile=fold")?.setup == false)
precondition(request("setup?profile=tablet")?.profile == .tablet)
precondition(request("setup?profile=invalid") == nil)
precondition(request("setup?profile=tablet&profile=phone") == nil)
precondition(request("show?other=fold") == nil)
precondition(request("other") == nil)
precondition(ManagedAndroid.Profile.matching("DeviceLoomAI_Android_16_tablet_NotAnID0") == nil)
let phone = try ManagedAndroid.start()
precondition(phone.name.range(of: #"^DeviceLoomAI_Android_16_[0-9a-f]{8}$"#, options: .regularExpression) != nil)
var namesSeen = Set<String>()
for profile in ManagedAndroid.Profile.allCases {
    let managed = try ManagedAndroid.start(profile)
    precondition(namesSeen.insert(managed.name).inserted)
    precondition(managed.name == profile.avdName && ManagedAndroid.Profile.matching(managed.name) == profile)
    let config = DeviceTools.managedAndroidRoot.appendingPathComponent("avd/\(managed.name).avd/config.ini")
    let content = try String(contentsOf: config, encoding: .utf8)
    let atBoot = config.deletingLastPathComponent().appendingPathComponent("boot.ini")
    let compact = try String(contentsOf: atBoot, encoding: .utf8)
    let expected = [ManagedAndroid.Profile.phone: (720, 1600, 280), .fold: (1384, 1434, 260), .tablet: (1920, 1200, 240)][profile]!
    precondition(compact.contains("hw.lcd.width=\(expected.0)\nhw.lcd.height=\(expected.1)\nhw.lcd.density=\(expected.2)\n"))
    if profile == .fold {
        precondition(compact.contains("hw.displayRegion.0.1.width=720\nhw.displayRegion.0.1.height=1616\n"))
        precondition(compact.contains("hw.sensor.hinge.areas=692-0-0-1434\n"))
    }
    let width = [ManagedAndroid.Profile.phone: 1080, .fold: 2076, .tablet: 2560][profile]!
    precondition(content.contains("hw.lcd.width=\(width)\n"))
    precondition(managed.supportsFolding == (profile == .fold))
    if profile == .fold { precondition(content.contains("hw.displayRegion.0.1.height=2424")) }
    precondition(profile.lastLaunchMode == .lowMemory)
    precondition(profile.lastLaunchMemoryMB == 1536)
    let reused = try ManagedAndroid.start(profile, mode: .performance)
    precondition(reused.serial == managed.serial && reused.name == managed.name)
    precondition(profile.lastLaunchMode == .lowMemory)
    try FileManager.default.removeItem(atPath: marker)
    // Recover native dimensions even if the workbench quit during a compact boot.
    try compact.write(to: config, atomically: true, encoding: .utf8)
    for mode in [ManagedAndroid.LaunchMode.balanced, .performance, .minimal] {
        let restarted = try ManagedAndroid.start(profile, mode: mode)
        precondition(restarted.name == managed.name && profile.lastLaunchMode == mode)
        let after = try String(contentsOf: config, encoding: .utf8)
        precondition(after == content)
        let native = try String(contentsOf: atBoot, encoding: .utf8)
        precondition(native == (mode == .minimal ? compact : content))
        try FileManager.default.removeItem(atPath: marker)
    }
}
// SDKs that enforce a larger minimum should still boot and report the effective budget.
try Data().write(to: URL(fileURLWithPath: marker + ".reject"))
let compatible = try ManagedAndroid.start(.fold, mode: .minimal)
precondition(compatible.name == ManagedAndroid.Profile.fold.avdName)
precondition(ManagedAndroid.Profile.fold.lastLaunchMode == .lowMemory)
precondition(ManagedAndroid.Profile.fold.lastLaunchMemoryMB == 1536)
try FileManager.default.removeItem(atPath: marker)
try FileManager.default.removeItem(atPath: marker + ".reject")
let fold = ManagedAndroid.Profile.fold
let dir = DeviceTools.managedAndroidRoot.appendingPathComponent("avd/\(fold.avdName).avd")
let config = dir.appendingPathComponent("config.ini")
let original = try String(contentsOf: config, encoding: .utf8)
try "hw.ramSize = 2048\n".write(to: dir.appendingPathComponent("hardware-qemu.ini"), atomically: true, encoding: .utf8)
precondition(fold.lastLaunchMemoryMB == 2048)
try Data().write(to: URL(fileURLWithPath: marker + ".locked"))
do {
    _ = try ManagedAndroid.start(.fold, mode: .minimal)
    fatalError("A locked emulator should not start")
} catch {
    precondition(error.localizedDescription.contains("AVD is locked"))
}
let restored = try String(contentsOf: config, encoding: .utf8)
precondition(restored == original)
try ManagedAndroid.Profile.allCases.map(\.avdName).joined(separator: "\n").appending("\n")
    .write(toFile: marker, atomically: true, encoding: .utf8)
SWIFT

xcrun swiftc src/AppLanguage.swift src/DeviceTools.swift src/CaptureRuntime.swift src/AndroidDevice.swift src/ManagedAndroid.swift "$scratch/main.swift" -o "$scratch/check"
PATH="$scratch:$PATH" SIM_USE_ADB="$scratch/adb" DEVICELOOM_LAUNCH_LOG="$scratch/log" \
    DEVICELOOM_LAUNCH_AVD="$scratch/avd" ANDROID_HOME="$scratch/sdk" \
    DEVICELOOM_ANDROID_ROOT="$scratch/managed" "$scratch/check"
cat > "$scratch/expected" <<'EXPECTED'
simslim boot B691E63D-CAB5-445F-95AA-C7A62E823ED9
simslim on B691E63D-CAB5-445F-95AA-C7A62E823ED9 --no-reboot
xcrun simctl bootstatus B691E63D-CAB5-445F-95AA-C7A62E823ED9 -b
avdslim start QA_Android --headless --cold --no-slim -- -no-snapshot-save
avdslim on emulator-5568 --skip=animations,bluetooth,bglimit,sync,location,setup
emulator -avd QA_Stock -no-window
adb -s emulator-5568 emu kill
EXPECTED
while IFS= read -r name; do
    printf 'emulator -avd %s -no-window -accel on -gpu host -no-snapshot -memory 1536 -lowram -no-audio -camera-back none -camera-front none -no-boot-anim\n' "$name" >> "$scratch/expected"
    printf 'emulator -avd %s -no-window -accel on -gpu host -no-snapshot -memory 2048 -lowram -camera-back emulated -camera-front emulated\n' "$name" >> "$scratch/expected"
    printf 'emulator -avd %s -no-window -accel on -gpu host -no-snapshot -memory 4096 -camera-back emulated -camera-front emulated\n' "$name" >> "$scratch/expected"
    printf 'emulator -avd %s -no-window -accel on -gpu host -no-snapshot -memory 1280 -lowram -no-audio -camera-back none -camera-front none -no-boot-anim\n' "$name" >> "$scratch/expected"
done < "$scratch/avd"
for budget in 1280 1536 1280; do
    printf 'emulator -avd %s -no-window -accel on -gpu host -no-snapshot -memory %s -lowram -no-audio -camera-back none -camera-front none -no-boot-anim\n' "$(tail -1 "$scratch/avd")" "$budget" >> "$scratch/expected"
done
diff -u "$scratch/expected" "$scratch/log"
