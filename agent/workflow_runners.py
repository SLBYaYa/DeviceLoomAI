"""External, device-scoped build and test runners."""
import asyncio
import json
import os
from pathlib import Path
import re

from metro import process_options, terminate
from devices import target_id, device_kind
from device_backend import app_action, tool_path


async def logged_command(command, log, *, cwd=None, env=None, timeout=1800):
    environment = {**os.environ, **(env or {})}
    environment["PATH"] = environment.get("PATH", "") + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    with log.open("ab") as stream:
        proc = await asyncio.create_subprocess_exec(*map(str, command), cwd=cwd, env=environment,
                stdout=stream, stderr=asyncio.subprocess.STDOUT, stdin=asyncio.subprocess.DEVNULL,
                **process_options())
        try:
            await asyncio.wait_for(proc.wait(), timeout)
        finally:
            if proc.returncode is None:
                await terminate(proc)
    if proc.returncode:
        raise ValueError(f"{Path(command[0]).name} exited {proc.returncode}. See {log}")


async def maestro(record, path, device):
    await logged_command(["maestro", "--device", target_id(device), "test", "--format", "junit",
                          "--output", record.path / "maestro.xml", "--test-output-dir", record.path / "maestro",
                          path], record.path / "runner.log", cwd=path.parent)
    record.data["artifacts"]["maestro"] = "maestro.xml"


async def typescript(record, path, device):
    env = dict(SIMGRID_DEVICE=device, SIM_USE_DEVICE=target_id(device), SIMGRID_RUN_DIR=str(record.path),
               SIMGRID_TEST_DRIVER=str(Path(__file__).with_name("test_driver.mjs")))
    if device_kind(device) == "android":
        env["ANDROID_SERIAL"] = target_id(device)
    await logged_command(["node", "--test", path], record.path / "runner.log", cwd=path.parent, env=env)


async def gradle(run, record, project, device, module, variant, test, package):
    if device_kind(device) != "android":
        raise ValueError("Gradle requires a claimed Android device")
    project = Path(project).expanduser().resolve()
    wrapper = project / "gradlew"
    if not wrapper.is_file() or not os.access(wrapper, os.X_OK):
        raise ValueError("The project must contain an executable gradlew")
    if not re.fullmatch(r"[A-Za-z0-9_-]+(?::[A-Za-z0-9_-]+)*", module) or not re.fullmatch(r"[A-Za-z][A-Za-z0-9]*", variant):
        raise ValueError("Invalid Android module or variant name")
    if not test and not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)+", package):
        raise ValueError("Supply an Android package to launch")
    suffix = variant[0].upper() + variant[1:]
    task = "connected" + suffix + "AndroidTest" if test else "assemble" + suffix
    serial = target_id(device)
    log = record.path / "runner.log"
    try:
        await logged_command([wrapper, ":" + module + ":" + task], log, cwd=project, env={"ANDROID_SERIAL": serial})
    finally:
        if test:
            from shutil import copytree
            directory = project.joinpath(*module.split(":")) / "build/outputs/androidTest-results/connected"
            if directory.is_dir():
                copytree(directory, record.path / "android-test-results")
                record.data["artifacts"]["android_tests"] = "android-test-results"
    if test:
        return
    directory = project.joinpath(*module.split(":")) / "build/outputs/apk"
    matches = []
    for metadata in directory.glob("**/output-metadata.json"):
        output = json.loads(metadata.read_text())
        if output.get("variantName", "").casefold() != variant.casefold() or output.get("applicationId") != package:
            continue
        for entry in output.get("elements", []):
            if not entry.get("filters"):
                apk = (metadata.parent / entry["outputFile"]).resolve()
                if apk.is_relative_to(directory) and apk.is_file():
                    matches.append(apk)
    if len(matches) != 1:
        raise ValueError(f"Expected one universal {variant} APK for {package}, found {len(matches)}")
    adb = os.environ.get("SIM_USE_ADB") or tool_path("adb") or "adb"
    await logged_command([adb, "-s", serial, "install", "-r", matches[0]], log)
    launch = await app_action(run, device, "launch", package)
    with log.open("a") as stream:
        stream.write(launch + "\n")
    record.data["apk"] = str(matches[0])
