#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/go/bin"

ensure_cli() {
    local cli="$1" formula="$2"
    if command -v "$cli" >/dev/null; then
        return 0
    fi
    if ! command -v brew >/dev/null; then
        echo "缺少 $cli。请先安装 Homebrew，或按 README 安装该工具。" >&2
        return 1
    fi
    brew install "$formula" && command -v "$cli" >/dev/null
}

python_bin=${PYTHON:-python3}
xcrun --sdk iphonesimulator --show-sdk-path >/dev/null
ensure_cli sim-use lycorp-jp/tap/sim-use || exit 1
ensure_cli simslim mobai-app/tap/simslim || echo "SimSlim 未就绪，可按 README 补装 iOS 精简工具。" >&2
bash ./scripts/setup-avdslim.sh || echo "avdslim 未就绪，可按 README 补装 Android 精简工具。" >&2
PYTHON="$python_bin" ./scripts/setup-network-capture.sh || echo "抓包组件暂未安装，可稍后运行 ./scripts/setup-network-capture.sh。"
if ! "$python_bin" -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2>/dev/null &&
   [ -x build/capture-venv/bin/python ]; then
    python_bin=build/capture-venv/bin/python
fi
"$python_bin" -c 'import sys;sys.exit(0 if sys.version_info >= (3,10) else "需要 Python 3.10 或更新版本，可通过 PYTHON 指定路径")'
./build.sh
./scripts/build-dashboard-preview.sh
"$python_bin" -m venv build/agent-venv
build/agent-venv/bin/python -m pip --disable-pip-version-check install -r agent/requirements.txt
echo "DeviceLoomAI 已就绪。运行 open build/DeviceLoomAI.app 启动工作台。"
