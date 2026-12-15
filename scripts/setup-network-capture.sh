#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python_bin=""
for candidate in "${PYTHON:-python3}" python3.13 python3.12 python3.14; do
    if command -v "$candidate" >/dev/null && "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 12))'; then
        python_bin="$candidate"
        break
    fi
done
if [ -z "$python_bin" ]; then
    if ! command -v brew >/dev/null; then
        echo "网络抓包需要 Python 3.12 或更新版本。" >&2
        exit 1
    fi
    brew install python@3.13
    python_bin="$(brew --prefix python@3.13)/bin/python3.13"
fi
"$python_bin" -m venv build/capture-venv
build/capture-venv/bin/python -m pip --disable-pip-version-check install 'mitmproxy>=12.3,<13'
build/capture-venv/bin/python agent/capture_service.py --prepare-ca
echo "网络抓包已就绪。"
