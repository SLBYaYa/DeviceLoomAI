"""Build, install, and run one test flow on multiple leased devices."""
import asyncio
from collections import defaultdict
from pathlib import Path

from pydantic import BaseModel, ConfigDict, Field

from device_backend import app_action, app_id, inventory
from devices import canonical_device, device_kind
from run_records import Run
from workflows import android, capture, workflow
from xcode import perform as build_ios


class MatrixTarget(BaseModel):
    model_config = ConfigDict(extra="forbid")

    device: str = Field(description="Device identifier returned by list_devices")
    app: str | None = Field(None, description="Installed bundle ID or Android package to launch")
    artifact: str | None = Field(None, description="Local .app or .apk to install; set app to its identifier")
    project: str | None = Field(None, description="Local Xcode project/workspace or Gradle project to build and install")
    scheme: str | None = Field(None, description="Xcode scheme when project is supplied for iOS")
    module: str = Field("app", description="Gradle module when project is supplied for Android")
    variant: str = Field("debug", description="Gradle build variant when project is supplied for Android")


def checked_targets(targets):
    devices = set()
    checked = []
    for item in targets:
        target = MatrixTarget.model_validate(item)
        device = canonical_device(target.device)
        kind = device_kind(device)
        if device in devices:
            raise ValueError("Choose distinct device IDs for matrix targets")
        devices.add(device)
        if target.app is not None:
            app_id(target.app)
        if target.project is not None:
            project = Path(target.project).expanduser().resolve()
            if target.artifact is not None:
                raise ValueError(f"{device}: choose a source project or an installable artifact")
            if not project.is_dir():
                raise ValueError(f"{device}: project directory does not exist")
            if kind == "android" and not target.app:
                raise ValueError(f"{device}: Android builds require an app package in the app field")
            if kind != "android" and (project.suffix not in {".xcodeproj", ".xcworkspace"} or not target.scheme):
                raise ValueError(f"{device}: Xcode builds require an .xcodeproj or .xcworkspace and a scheme")
            target = target.model_copy(update={"project": str(project)})
        if target.artifact is not None:
            artifact = Path(target.artifact).expanduser().resolve()
            suffix = ".apk" if kind == "android" else ".app"
            if artifact.suffix != suffix or not (artifact.is_file() if kind == "android" else artifact.is_dir()):
                raise ValueError(f"{device}: provide an existing {suffix}")
            if not target.app:
                raise ValueError(f"{device}: specify the installed app ID to launch the artifact")
            target = target.model_copy(update={"artifact": str(artifact)})
        checked.append(target.model_copy(update={"device": device}))
    if not checked:
        raise ValueError("Provide at least one device for the matrix")
    return checked


def evidence(result):
    if not result.get("directory"):
        return {}
    directory = Path(result["directory"])
    artifacts = {key: str(directory / value) for key, value in result.get("artifacts", {}).items()}
    for key in ("log", "result_bundle"):
        if result.get(key) and Path(result[key]).exists():
            artifacts[key] = str(result[key])
    return {"directory": str(directory), "artifacts": artifacts}


def failure(stage, error, result):
    step = next((item for item in result.get("steps", []) if item.get("status") == "failed"), {})
    info = {"stage": stage, "error": step.get("error") or str(error) or type(error).__name__,
            "artifacts": evidence(result).get("artifacts", {})}
    info.update({key: step[key] for key in ("line", "step_id", "name") if key in step})
    if step.get("artifacts") and result.get("directory"):
        p = Path(result["directory"])
        info["artifacts"].update({key: str(p / value) for key, value in step["artifacts"].items()})
    return info


async def run_target(run, leases, close_controls, available, target, path, options, project_locks, record, index, row):
    device = target.device
    kind = device_kind(device)
    acquired = False
    stage = "claim"
    row["status"] = "running"
    record.save()
    try:
        if device not in leases.files:
            if device not in available:
                raise ValueError(f"{device} is not connected and available")
            leases.claim(device)
            acquired = True
        app = target.app
        if target.project is not None:
            stage = "build"
            if kind == "android":
                # Gradle modules share generated outputs within an application project.
                async with project_locks[target.project]:
                    result = await android(run, device, target.project, target.module, target.variant, app)
            else:
                result = await build_ios(run, target.project, target.scheme, device, test=False)
                app = target.app or result.get("bundle_id")
            row["stages"].append({"name": stage, "status": "passed", **evidence(result)})
        else:
            if target.artifact:
                stage = "install"
                await app_action(run, device, stage, target.artifact)
                row["stages"].append({"name": stage, "status": "passed"})
            if app:
                stage = "launch"
                await app_action(run, device, stage, app)
                row["stages"].append({"name": stage, "status": "passed"})
        stage = "workflow"
        result = await workflow(run, device, path, bundle_id=app, **options)
        row["stages"].append({"name": stage, "status": "passed", **evidence(result)})
        row["status"] = "passed"
    except Exception as error:
        result = getattr(error, "run_result", {})
        row["status"] = "failed"
        row["stages"].append({"name": stage, "status": "failed", **evidence(result)})
        first_failure = row["first_failure"] = failure(stage, error, result)
        if stage != "claim" and "screen" not in first_failure["artifacts"]:
            evidence_step = {"artifacts": {}}
            try:
                await capture(run, device, record, index, evidence_step)
            except Exception as capture_error:
                evidence_step.setdefault("capture_errors", {})["capture"] = str(capture_error) or type(capture_error).__name__
            first_failure["artifacts"].update({key: str(record.path / value)
                                              for key, value in evidence_step["artifacts"].items()})
            if evidence_step.get("capture_errors"):
                first_failure["capture_errors"] = evidence_step["capture_errors"]
    finally:
        try:
            if acquired:
                try:
                    await close_controls(device)
                finally:
                    leases.release(device)
        except Exception as error:
            row["status"] = "failed"
            row["stages"].append({"name": "release", "status": "failed", "error": str(error)})
            row.setdefault("first_failure", failure("release", error, {}))
        finally:
            record.save()


async def execute_matrix(run, leases, queues, close_controls, path, targets, *, screenshots=False, recording=False,
                         device_logs=False, planner=None, params=None, parallelism=4):
    targets = checked_targets(targets)
    source = Path(path).expanduser().resolve()
    if not source.is_file():
        raise ValueError("Provide an existing test file")
    if parallelism < 1:
        raise ValueError("parallelism must be at least 1")
    limit = asyncio.Semaphore(parallelism)
    project_locks = defaultdict(asyncio.Lock)
    # A single discovery call serves the whole matrix, even on SSH/CI hosts.
    available = {item["udid"] for item in await inventory(run)} if any(t.device not in leases.files for t in targets) else set()
    options = dict(screenshots=screenshots, recording=recording, device_logs=device_logs, planner=planner, params=params)
    record = Run("matrix", source.name, None)
    rows = record.data["devices"] = [{"device": target.device, "status": "pending", "stages": []} for target in targets]

    async def worker(index, target, row):
        async with limit, queues[target.device]:
            await run_target(run, leases, close_controls, available, target, str(source),
                             options, project_locks, record, index, row)

    try:
        await asyncio.gather(*(worker(index, target, row)
                               for index, (target, row) in enumerate(zip(targets, rows), 1)))
    except asyncio.CancelledError:
        for row in rows:
            if row["status"] in {"running", "pending"}:
                row["status"] = "cancelled"
        record.finish("cancelled", "Matrix cancelled")
        raise
    status = "passed" if all(row["status"] == "passed" for row in rows) else "failed"
    record.data["steps"] = [{"name": row["device"], "status": row["status"],
                             "artifacts": {}, **({"error": row["first_failure"]["error"]} if "first_failure" in row else {})}
                            for row in rows]
    record.finish(status, "One or more devices failed" if status == "failed" else None)
    return record.result()


def register(mcp, leases, queues, run, close_controls):
    @mcp.tool()
    async def run_device_matrix(path: str, targets: list[MatrixTarget], screenshots: bool = False,
                                recording: bool = False, device_logs: bool = False, planner: str | None = None,
                                params: dict | None = None, parallelism: int = 4) -> dict:
        """Run a test concurrently on distinct devices, optionally build or install, and report first failures."""
        return await execute_matrix(run, leases, queues, close_controls, path, targets, screenshots=screenshots,
                                    recording=recording, device_logs=device_logs, planner=planner, params=params,
                                    parallelism=parallelism)
