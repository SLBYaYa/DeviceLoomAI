#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -parse-as-library src/AppLanguage.swift src/DeviceTools.swift src/Performance*.swift \
    tests/PerformanceSmoke.swift -o "$scratch/performance"
"$scratch/performance" "$@"
