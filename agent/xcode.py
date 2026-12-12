"""Xcode build and test operations targeting a claimed iOS device."""
import asyncio
import hashlib
import json
import plistlib
from pathlib import Path
from devices import target_id, device_kind
from device_backend import app_action
from native_debug import debug_library, launch_native_debug
from run_records import Run
from workflow_runners import logged_command


def project_arguments(project, scheme, device=None):
    path = Path(project).expanduser().resolve()
    flags = {".xcworkspace": "-workspace", ".xcodeproj": "-project"}
    if path.suffix not in flags or not path.is_dir():
        raise ValueError("Provide the path of an existing .xcworkspace or .xcodeproj")
    if not scheme.strip() or scheme.startswith("-"):
        raise ValueError("Provide an Xcode scheme name")
    destination = "generic/platform=iOS"
    if device is not None:
        kind = device_kind(device)
        if kind == "android":
            raise ValueError("Xcode requires an iOS target")
        platform = "iOS" if kind == "iphone" else "iOS Simulator"
        destination = f"platform={platform},id={target_id(device)}"
    return [flags[path.suffix], str(path), "-scheme", scheme, "-destination", destination]


async def perform(run, project, scheme, device, *, test, native_reload=False):
    args = project_arguments(project, scheme, device)
    if native_reload and (test or device_kind(device) != "simulator"):
        raise ValueError("Native hot reload requires an iOS Simulator Debug build")
    if native_reload:
        args += ["-configuration", "Debug", "EMIT_FRONTEND_COMMAND_LINES=YES", "COMPILATION_CACHE_ENABLE_CACHING=NO"]
    record = Run("test" if test else "build", scheme, device)
    record.data["artifacts"]["log"] = "xcodebuild.log"
    try:
        result = await _perform(run, args, scheme, device, test, record, native_reload)
    except asyncio.CancelledError:
        record.finish("cancelled", "Cancelled")
        raise
    except Exception as error:
        record.finish("failed", str(error) or type(error).__name__)
        error.run_result = record.result()
        raise
    record.finish("passed")
    return {**result, "id": record.data["id"], "directory": str(record.path)}


async def _perform(run, args, scheme, device, test, record, native_reload):
    directory = record.path
    root = directory.parent
    # Xcode can reuse compilation between runs on the same project and simulator.
    cache_key = hashlib.sha256(json.dumps(args).encode()).hexdigest()[:24]
    derived = root.parent / "DerivedData" / cache_key
    args += ["-derivedDataPath", str(derived)]
    bundle = directory / "Result.xcresult"
    log = directory / "xcodebuild.log"
    command = ["xcrun", "xcodebuild", *args, "-resultBundlePath", str(bundle)]
    if test:
        command += ["-parallel-testing-enabled", "NO", "test"]
    else:
        command += ["build"]
    with log.open("wb") as stream:
        process = await asyncio.create_subprocess_exec(*command, stdout=stream, stderr=asyncio.subprocess.STDOUT)
        try:
            await asyncio.wait_for(process.wait(), timeout=1800)
        finally:
            if process.returncode is None:
                process.kill()
                await process.wait()
    result = {"udid": device, "result_bundle": str(bundle), "log": str(log)}
    if bundle.is_dir():
        record.data["artifacts"]["result_bundle"] = bundle.name
    if test and bundle.is_dir():
        try:
            summary = json.loads(await run("xcrun", "xcresulttool", "get", "test-results",
                                           "summary", "--path", str(bundle)))
            result["tests"] = {key: summary[key] for key in
                               ("totalTestCount", "passedTests", "failedTests", "skippedTests", "testFailures")
                               if key in summary}
        except (ValueError, OSError, asyncio.TimeoutError):
            # Older Xcode versions can still open the result bundle in the GUI.
            pass
    if process.returncode:
        failures = result.get("tests", {}).get("testFailures", [])
        detail = json.dumps(failures[:3], ensure_ascii=False) if failures else ""
        raise ValueError(f"xcodebuild exited {process.returncode}. {detail} Log: {log}. Result: {bundle}")
    if test:
        return result
    settings = json.loads(await run("xcrun", "xcodebuild", *args, "-showBuildSettings", "-json", timeout=120))
    apps = set()
    for entry in settings:
        values = entry["buildSettings"]
        if values.get("PRODUCT_TYPE") == "com.apple.product-type.application":
            apps.add(Path(values["TARGET_BUILD_DIR"]) / values["FULL_PRODUCT_NAME"])
    if len(apps) != 1:
        raise ValueError(f"Expected one iOS application in scheme {scheme}, found {len(apps)}. Build log: {log}")
    app = apps.pop()
    identifier = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"]
    result.update(app=str(app), bundle_id=identifier)
    if native_reload:
        plugin_log = record.path / "native-debug-build.log"
        record.data["artifacts"]["native_debug_build"] = plugin_log.name
        plugin = await debug_library(run, root.parent, plugin_log)
        logs = list((derived / "Logs/Build").glob("*.xcactivitylog"))
        if not logs:
            raise ValueError("Xcode did not produce a build log for native hot reload")
        build_log = max(logs, key=lambda file: file.stat().st_mtime_ns)
    await app_action(run, device, "install", str(app))
    if native_reload:
        result["native_reload"] = await launch_native_debug(run, device, identifier, Path(args[1]).parent, plugin, build_log)
    else:
        await app_action(run, device, "launch", identifier)
    return result

async def archive_and_export(project, scheme, export_options):
    """Archive for generic iOS and export a signed IPA to the local run directory."""
    options = Path(export_options).expanduser().resolve()
    if not options.is_file():
        raise ValueError("Provide an Xcode ExportOptions.plist")
    config = plistlib.loads(options.read_bytes())
    if not isinstance(config, dict) or config.get("destination", "export") != "export":
        raise ValueError("Local export requires destination=export")
    args = project_arguments(project, scheme)
    record = Run("archive", scheme, None)
    log = record.path / "xcodebuild.log"
    record.data["artifacts"]["log"] = log.name
    bundle = record.path / "App.xcarchive"
    output = record.path / "Export"
    try:
        await logged_command(["xcrun", "xcodebuild", *args, "-archivePath", bundle, "archive"], log)
        record.data["artifacts"]["archive"] = bundle.name
        await logged_command(["xcrun", "xcodebuild", "-exportArchive", "-archivePath", bundle,
                              "-exportOptionsPlist", options, "-exportPath", output], log)
        ipas = list(output.glob("*.ipa"))
        if not ipas:
            raise ValueError(f"Xcode export produced no IPA. See {log}")
        record.data["artifacts"]["export"] = output.name
        record.data["ipas"] = [str(path) for path in ipas]
    except asyncio.CancelledError:
        record.finish("cancelled", "Cancelled")
        raise
    except Exception as error:
        record.finish("failed", str(error) or type(error).__name__)
        raise
    record.finish("passed")
    return record.result()
