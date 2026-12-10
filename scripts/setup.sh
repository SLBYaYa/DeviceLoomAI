#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v sim-use >/dev/null; then
    echo "缺少 sim-use。请按 README 安装 Homebrew 依赖。" >&2
    exit 1
fi
python_bin=${PYTHON:-python3}
"$python_bin" -c 'import sys;sys.exit(0 if sys.version_info >= (3,10) else "需要 Python 3.10 或更新版本，可通过 PYTHON 指定路径")'
xcrun --sdk iphonesimulator --show-sdk-path >/dev/null
./build.sh
"$python_bin" -m venv build/agent-venv
build/agent-venv/bin/python -m pip --disable-pip-version-check install -r agent/requirements.txt
echo "DeviceLoomAI 已就绪。运行 open build/DeviceLoomAI.app 启动工作台。"
