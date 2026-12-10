"""Small command-line entry for projects without the macOS desktop app."""
from pathlib import Path
import subprocess
import sys
if __name__ == "__main__":
    root = Path(__file__).resolve().parent
    actions = {"ci": "ci.py", "dashboard": "dashboard.py", "device": "control.py"}
    if len(sys.argv) < 2 or sys.argv[1] not in actions:
        sys.exit("Usage: python agent/workspace_cmd.py {ci|dashboard|device} ...")
    sys.exit(subprocess.call([sys.executable, str(root / actions[sys.argv[1]]), *sys.argv[2:]]))
