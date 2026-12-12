"""Xcode build and test operations targeting a claimed iOS device."""
import asyncio
import hashlib
import json
import os
import plistlib
import re
from pathlib import Path
from devices import target_id, device_kind
from device_backend import app_action
from native_debug import debug_library, launch_native_debug
from native_refresh import remember, snapshot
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


def app_build_settings(settings):
    return [entry["buildSettings"] for entry in settings
            if entry["buildSettings"].get("PRODUCT_TYPE") == "com.apple.product-type.application"]


def automatic_native_reload(settings):
    apps = app_build_settings(settings)
    return (len(apps) == 1 and apps[0].get("PLATFORM_NAME") == "iphonesimulator"
            and re.match(r"^debug(?:$|[-_ ])", apps[0].get("CONFIGURATION") or "", re.IGNORECASE) is not None)


async def perform(run, project, scheme, device, *, test, native_reload=None):
    args = project_arguments(project, scheme, device)
    if native_reload and (test or device_kind(device) != "simulator"):
        raise ValueError("Native hot reload requires an iOS Simulator Debug build")
    if native_reload:
        args += ["-configuration", "Debug"]
    record = Run("test" if test else "build", scheme, device)
    record.data["artifacts"]["log"] = "xcodebuild.log"
    try:
        project_path = Path(args[1])
        local_preview = not test and device_kind(device) == "simulator"
        sources_before = await asyncio.to_thread(snapshot, project_path.parent) if local_preview else None
        result = await _perform(run, args, scheme, device, test, record, native_reload)
        if local_preview:
            await asyncio.to_thread(remember, device, project_path, scheme, native_reload,
                                    result.get("native_reload"), previous=sources_before)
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
    settings = None
    enabled = False
    if not test and native_reload is not False and device_kind(device) == "simulator":
        try:
            settings = json.loads(await run("xcrun", "xcodebuild", *args, "-showBuildSettings", "-json", timeout=120))
            enabled = automatic_native_reload(settings)
        except (ValueError, OSError, TimeoutError):
            if native_reload is True:
                raise
        if native_reload is True and not enabled:
            raise ValueError("Native hot reload requires a single iOS Simulator Debug app target")
        if enabled:
            args += ["EMIT_FRONTEND_COMMAND_LINES=YES", "COMPILATION_CACHE_ENABLE_CACHING=NO"]
    bundle = directory / "Result.xcresult"
    log = directory / "xcodebuild.log"
    command = ["xcrun", "xcodebuild", *args, "-resultBundlePath", str(bundle)]
    if test:
        command += ["-parallel-testing-enabled", "NO", "test"]
    else:
        command += ["build"]
    environment = os.environ.copy()
    if enabled and not environment.get("XCODE_XCCONFIG_FILE"):
        debug_flags = directory / "DeviceLoomNativeDebug.xcconfig"
        debug_flags.write_text("OTHER_LDFLAGS[sdk=iphonesimulator*] = $(inherited) -Xlinker -interposable\n")
        environment["XCODE_XCCONFIG_FILE"] = str(debug_flags)
    with log.open("wb") as stream:
        process = await asyncio.create_subprocess_exec(*command, stdout=stream, stderr=asyncio.subprocess.STDOUT,
                                                       env=environment)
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
    if settings is None:
        settings = json.loads(await run("xcrun", "xcodebuild", *args, "-showBuildSettings", "-json", timeout=120))
    apps = {Path(values["TARGET_BUILD_DIR"]) / values["FULL_PRODUCT_NAME"] for values in app_build_settings(settings)}
    if len(apps) != 1:
        raise ValueError(f"Expected one iOS application in scheme {scheme}, found {len(apps)}. Build log: {log}")
    app = apps.pop()
    identifier = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"]
    result.update(app=str(app), bundle_id=identifier)
    plugin = None
    if enabled:
        plugin_log = record.path / "native-debug-build.log"
        record.data["artifacts"]["native_debug_build"] = plugin_log.name
        try:
            logs = list((derived / "Logs/Build").glob("*.xcactivitylog"))
            if not logs:
                raise ValueError("Xcode did not produce a build log for native hot reload")
            build_log = max(logs, key=lambda file: file.stat().st_mtime_ns)
            plugin = await debug_library(run, root.parent, plugin_log)
        except (ValueError, OSError, TimeoutError) as error:
            if native_reload is True:
                raise
            result["native_reload"] = {"status": "unavailable", "reason": str(error)}
    await app_action(run, device, "install", str(app))
    if plugin is None:
        await app_action(run, device, "launch", identifier)
    else:
        try:
            result["native_reload"] = await launch_native_debug(run, device, identifier, Path(args[1]).parent, plugin, build_log)
        except (ValueError, OSError, TimeoutError) as error:
            if native_reload is True:
                raise
            result["native_reload"] = {"status": "unavailable", "reason": str(error)}
            await run("xcrun", "simctl", "launch", "--terminate-running-process", target_id(device), identifier)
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
