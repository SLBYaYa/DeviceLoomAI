#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

supported() {
    local path="$1" output
    [[ -x "$path" ]] || return 1
    output=$("$path" version 2>/dev/null) || return 1
    [[ "$output" =~ ([0-9]+)\.([0-9]+)\.([0-9]+) ]] || return 1
    (( BASH_REMATCH[1] > 1 ||
       (BASH_REMATCH[1] == 1 && (BASH_REMATCH[2] > 0 || BASH_REMATCH[3] >= 18)) ))
}

tools_dir="$PWD/build/tools"
existing=$(PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/go/bin" command -v avdslim || true)
if supported "$tools_dir/avdslim" || supported "$existing"; then
    exit 0
fi

# Pinned to the release that restores original Android package overrides.
version=v1.0.18
case "$(uname -m)" in
    arm64)
        arch=arm64
        digest=1ee2eb7a44077e8887045cc6ccfe7037087bed5cabef9d19b9983a23d7d90fdd
        ;;
    x86_64)
        arch=amd64
        digest=6d21af1b183ae34a50e814dc23a9b423a298048c0bc4d2d0175c8edfd6ba82c6
        ;;
    *) echo "avdslim 不支持当前 Mac 架构。" >&2; exit 1 ;;
esac

scratch=$(mktemp -d)
staged=
trap 'rm -rf "$scratch"; if [[ -n "$staged" ]]; then rm -f "$staged"; fi' EXIT
package="avdslim_${version}_darwin_${arch}"
archive="$scratch/$package.tar.gz"
curl --fail --silent --show-error --location --proto '=https' --connect-timeout 15 --max-time 120 \
    "https://github.com/kdbhalala/avdslim/releases/download/$version/$package.tar.gz" -o "$archive"
printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 -c
tar -xzf "$archive" -C "$scratch" "$package/avdslim"
supported "$scratch/$package/avdslim" || { echo "无法运行下载的 avdslim。" >&2; exit 1; }
mkdir -p "$tools_dir"
staged=$(mktemp "$tools_dir/.avdslim.XXXXXX")
install -m 755 "$scratch/$package/avdslim" "$staged"
mv -f "$staged" "$tools_dir/avdslim"
staged=
echo "已安装 avdslim $version 到 build/tools。"
