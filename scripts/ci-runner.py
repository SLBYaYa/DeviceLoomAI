"""Entry point of the composite CI action. Creates only its own scratch simulator."""
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import mkdtemp
from uuid import uuid4
import shutil
import time

ROOT = Path(__file__).resolve().parents[1]


def simulator():
    data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))["devices"]
    requested = os.environ.get("SIMGRID_RUNTIME", "")
    def matched(runtime):
        return not requested or requested == runtime or runtime.endswith(".iOS-" + requested.replace(".", "-"))

    candidates = [(k, d) for k, devices in data.items() if ".iOS-" in k and matched(k) for d in devices
                  if d.get("isAvailable") and "iPhone" in d["deviceTypeIdentifier"]]
    if not candidates:
        raise RuntimeError("Install an iPhone simulator runtime on the runner")
    def version(entry):
        return tuple(int(n) for n in entry[0].split(".iOS-")[-1].split("-") if n.isdigit())
    runtime, model = max(candidates, key=version)
    return subprocess.check_output(["xcrun", "simctl", "create", "SimGrid CI "+uuid4().hex[:8],
                                    model["deviceTypeIdentifier"], runtime], text=True).strip()


def main():
    target = os.environ.get("SIMGRID_DEVICE", "")
    test = Path(os.environ["SIMGRID_TEST"]).resolve(strict=True)
    output = Path(mkdtemp(dir=os.environ.get("RUNNER_TEMP"), prefix="simgrid-runs-"))
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as file:
            file.write(f"runs={output}\nlabel={output.name}\n")
    subprocess.run([sys.executable, str(ROOT/"scripts/setup-agent.py")], check=True)
    python = ROOT / "build/agent-venv" / ("Scripts/python.exe" if os.name=="nt" else "bin/python")
    if sys.platform == "darwin" and not shutil.which("sim-use"):
        subprocess.run(["brew", "install", "lycorp-jp/tap/sim-use"], check=True)
    own = None
    try:
        if not target:
            if sys.platform != "darwin":
                raise ValueError("Specify an available device on this runner")
            own = target = simulator()
            boot = subprocess.run(["xcrun", "simctl", "bootstatus", target, "-b"], capture_output=True, text=True, timeout=420)
            print(boot.stdout, end="", flush=True)
            if boot.returncode or "Data Migration Failed" in boot.stdout:
                raise RuntimeError("Simulator did not become ready. Check the runtime or choose an installed version with SIMGRID_RUNTIME.")
        args = [str(python), str(ROOT/"agent/ci.py"), "workflow", "--device", target,
                "--hold-on-failure", os.environ.get("SIMGRID_HOLD","0"), str(test)]
        for env, flag in [("SIMGRID_RECORDING","--recording"),("SIMGRID_DEVICE_LOGS","--device-logs")]:
            if os.environ.get(env,"false").lower()=="true":
                args.append(flag)
        env = {**os.environ, "SIMGRID_RUNS": str(output)}
        retain_until = output / ".retain-until"
        if own:
            env["SIMGRID_CI_RETAIN_UNTIL"] = str(retain_until)
        result = subprocess.run(args, env=env)
        if own and retain_until.is_file():
            deadline = float(retain_until.read_text())
            retain_until.unlink()
            time.sleep(max(0, deadline - time.time()))
        if project := env.get("SIMGRID_PROJECT"):
            synced = subprocess.run([str(python), str(ROOT / "agent/team_sync.py"), "--project", project,
                                     "--upload-only"], env=env)
            return result.returncode or synced.returncode
        return result.returncode
    finally:
        if own:
            subprocess.run(["xcrun","simctl","shutdown",own], check=False)
            subprocess.run(["xcrun","simctl","delete",own], check=True)


if __name__ == "__main__":
    sys.exit(main())
