#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

ffmpeg -nostdin -loglevel error -f lavfi -i color=lime:size=144x256:rate=60 \
    -frames:v 1 -c:v libx264 -tune zerolatency -f h264 "$scratch/single.h264"
ffmpeg -nostdin -loglevel error -f lavfi -i testsrc2=size=144x256:rate=30 \
    -frames:v 60 -c:v libx264 -tune zerolatency -f h264 "$scratch/stream.h264"

xcrun clang -fobjc-arc -c src/AndroidVideo.m -o "$scratch/video.o"
common=(-parse-as-library -import-objc-header src/AndroidVideo.h "$scratch/video.o"
        -framework VideoToolbox -framework CoreMedia -framework CoreVideo)
xcrun swiftc "${common[@]}" src/AndroidFramedPreview.swift src/AppLanguage.swift src/DeviceTools.swift \
    tests/AndroidFramedVideoSmoke.swift -o "$scratch/framed"
xcrun swiftc "${common[@]}" tests/AndroidVideoSmoke.swift -o "$scratch/raw"
"$scratch/framed" "$scratch/single.h264"
"$scratch/raw" "$scratch/stream.h264"
