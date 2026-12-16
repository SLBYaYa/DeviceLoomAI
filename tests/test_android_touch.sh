#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/adb" <<'MOCK'
#!/bin/sh
test "$1" = -s && test "$2" = test-device && test "$3" = shell && test "$4" = -T || exit 1
if test "${ANDROID_TOUCH_TEST_MODE:-}" = unsupported; then
    printf 'unsupported\n'
    exit 1
fi
printf 'ready\n'
while IFS= read -r line; do
    printf '%s\n' "$line" >> "$ANDROID_TOUCH_TEST_LOG"
    if test "${ANDROID_TOUCH_TEST_MODE:-}" = lost; then exit 1; fi
    printf 'ok\n'
done
MOCK
chmod +x "$scratch/adb"
xcrun swiftc -parse-as-library src/AndroidTouchStream.swift src/AppLanguage.swift src/DeviceTools.swift tests/AndroidTouchStreamSmoke.swift -o "$scratch/check"
SIM_USE_ADB="$scratch/adb" ANDROID_TOUCH_TEST_LOG="$scratch/events" "$scratch/check"
cat > "$scratch/expected" <<'EXPECTED'
DOWN 25 100
MOVE 60 140
UP 99 0
DOWN 10 40
CANCEL 10 40
KEY 29 30 67
EXPECTED
diff -u "$scratch/expected" "$scratch/events"
ANDROID_TOUCH_TEST_MODE=unsupported SIM_USE_ADB="$scratch/adb" ANDROID_TOUCH_TEST_LOG="$scratch/unsupported" "$scratch/check"
test ! -e "$scratch/unsupported"
ANDROID_TOUCH_TEST_MODE=lost SIM_USE_ADB="$scratch/adb" ANDROID_TOUCH_TEST_LOG="$scratch/lost" "$scratch/check"
printf 'DOWN 25 100\n' > "$scratch/lost-expected"
diff -u "$scratch/lost-expected" "$scratch/lost"
