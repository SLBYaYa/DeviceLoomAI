#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/DeviceLoomAI"
cp -R README.md CHANGELOG.md STATUS.md action.yml .gitignore .codex assets scripts build.sh src tests agent docs examples "$stage/DeviceLoomAI/"
find "$stage/DeviceLoomAI" -name __pycache__ -type d -prune -exec rm -rf {} +
find "$stage/DeviceLoomAI" -name .DS_Store -delete
COPYFILE_DISABLE=1 tar -czf build/DeviceLoomAI-source.tar.gz -C "$stage" DeviceLoomAI
echo "build/DeviceLoomAI-source.tar.gz"
