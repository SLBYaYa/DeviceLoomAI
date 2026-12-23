#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
if [ -x build/tools/sim-use ]; then
    export PATH="$PWD/build/tools:$PATH" PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1
    unset PYTHONPATH PYTHONHOME
fi
if [ ! -x build/agent-venv/bin/python ]; then
    echo "请先运行 ./scripts/setup.sh 安装运行台依赖" >&2
    exit 1
fi
if [ "${1:-}" = url ]; then
    exec build/agent-venv/bin/python agent/dashboard.py "$@"
fi
exec build/agent-venv/bin/python agent/dashboard.py open "$@"
