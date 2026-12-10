"""Bootstrap the Python host/CLI on a machine with Python 3.10 or later."""
import os
import subprocess
import sys
from pathlib import Path

if sys.version_info < (3, 10):
    sys.exit("Python 3.10+ required")
project = Path(__file__).resolve().parents[1]
venv = project / "build" / "agent-venv"
subprocess.run([sys.executable, "-m", "venv", str(venv)], check=True)
python = venv / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
subprocess.run([str(python), "-m", "pip", "install", "-r", str(project / "agent/requirements.txt")], check=True)
print(f'{python} {project / "agent/control.py"} list_devices')
