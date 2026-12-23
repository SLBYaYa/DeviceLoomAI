#!/bin/bash
# Produce a relocatable runtime. Network and build tools are needed only by the packager.
set -euo pipefail
cd "$(dirname "$0")/.."
resources="${1:?expected bundle Resources directory}"
[ -x "$resources/simgrid-fold" ] && [[ "$resources" == */Contents/Resources ]] || { echo "Expected a built app Resources directory" >&2; exit 1; }
out="$resources/Runtime"
cache="${DEVICELOOM_BUILD_DIR:-build}/runtime-cache"
mkdir -p "$cache"
tmp=$(mktemp -d "$cache/tmp.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
case "$(uname -m)" in
  arm64) arch=aarch64; sha=d48c41b0e03bb060c3a87e18b00e4b1947671fb0286fa6c9066e1637f40c82c8 ;;
  x86_64) arch=x86_64; sha=f42a1c210e73a27dcbecb5bafc0ef6733b5d9f2606c73fc714ecef3e3428cfc0 ;;
  *) exit 1 ;;
esac
archive="$cache/$sha.tar.gz"
if [ ! -f "$archive" ]; then
  curl -fsSL --proto '=https' --retry 2 --max-time 180 \
    "https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.13.18%2B20261215-${arch}-apple-darwin-install_only_stripped.tar.gz" -o "$tmp/python.tgz"
  mv "$tmp/python.tgz" "$archive"
fi
printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c
export PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1
unset PYTHONPATH PYTHONHOME
key=$(shasum -a 256 scripts/runtime-requirements.txt | cut -c1-16)
python="$cache/$arch-$key-${sha:0:12}"
if [ ! -d "$python" ]; then
  tar -xzf "$archive" -C "$tmp"
  "$tmp/python/bin/python3" -m pip --disable-pip-version-check install --only-binary :all: --no-compile -r scripts/runtime-requirements.txt
  "$tmp/python/bin/python3" -m pip --disable-pip-version-check check
  mv "$tmp/python" "$python"
fi

# Never ship the packager's venv, local project paths, credentials or bytecode.
root="$tmp/Runtime"
tools="$root/build/tools"
mkdir -p "$root/agent" "$root/build/dashboard" "$tools"
cp agent/*.py "$root/agent/"
cp -R agent/web "$root/agent/"
mkdir -p "$root/scripts"
cp scripts/dashboard.sh "$root/scripts/"
cp -R "$python" "$root/build/agent-venv"
bin="$root/build/agent-venv/bin"
find "$bin" -type f ! -name python3.13 -delete
find "$bin" -type l ! -name python ! -name python3 -delete
find "$root" -name __pycache__ -type d -prune -exec rm -rf {} +
cp "${DEVICELOOM_BUILD_DIR:-build}/dashboard/preview" "$root/build/dashboard/"
cp "$resources/simgrid-fold" "$root/build/dashboard/panels"

# Native tools are resolved relative to the installed app, even when it is renamed.
slim="${SIMSLIM_PREFIX:-$(brew --prefix simslim)}"
use="${SIM_USE_PREFIX:-$(brew --prefix sim-use)}"
cp "$slim/bin/simslim" "$tools/"
cp "$slim/LICENSE" "$tools/simslim-LICENSE"
cp -R "$use/libexec/" "$tools/"
cp src/vendor/scrcpy/LICENSE "$tools/sim-use-LICENSE"
bash scripts/setup-avdslim.sh
avd=build/tools/avdslim
if [ ! -x "$avd" ]; then avd=$(command -v avdslim); fi
cp "$avd" assets/avdslim-LICENSE "$tools/"
"$tools/avdslim" version
"$tools/simslim" --version
"$tools/sim-use" --version
export PATH="$tools:$PATH"
PYTHONPATH="$root/agent" "$bin/python3" -c 'import dashboard, server; from mitmproxy.tools.dump import DumpMaster'
rm -rf "$out"
mv "$root" "$out"
