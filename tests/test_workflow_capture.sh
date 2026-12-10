#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc src/WorkflowCapture.swift tests/WorkflowCaptureSmoke.swift -o "$scratch/check"
"$scratch/check" "$scratch/recorded.mob"
python_bin=${PYTHON:-python3}
if [ -x build/agent-venv/bin/python ]; then
    python_bin=build/agent-venv/bin/python
fi
PYTHONPATH=agent "$python_bin" - "$scratch/recorded.mob" <<'PY'
from pathlib import Path
import sys

from workflow_dsl import parse

path = Path(sys.argv[1])
for platform in ("ios", "android"):
    steps = parse(path, platform, {"recorded_input_1": "fixture"})
    assert [step["action"] for _, step in steps] == ["tap", "long_press", "swipe", "paste", "assert_exists"]
    assert steps[3][1]["text"] == "fixture"
print("Recorded .mob parses on iOS and Android.")
PY
