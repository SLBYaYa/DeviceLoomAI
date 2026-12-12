"""Run SimGrid build and mobile test jobs on a local or self-hosted CI runner."""
import argparse
import asyncio
import json
from pathlib import Path
import sys


def add_workflow_arguments(job):
    job.add_argument("path")
    job.add_argument("--param", action="append", default=[], metavar="NAME=VALUE")
    job.add_argument("--recording", action="store_true")
    job.add_argument("--device-logs", action="store_true")
    job.add_argument("--planner", choices=["model", "codex", "external"])


async def main():
    from devices import canonical_device
    parser = argparse.ArgumentParser(description=__doc__)
    jobs = parser.add_subparsers(dest="action", required=True)
    for action in ("build", "test", "workflow", "android-build", "android-test", "e2e", "refresh"):
        job = jobs.add_parser(action)
        job.add_argument("--device", required=True, action="append", help="Device ID. Repeat to run a workflow in parallel.")
        job.add_argument("--hold-on-failure", type=int, default=0, metavar="SECONDS",
                         help="Keep the failed device claimed and live for inspection before release")
        if action not in {"workflow", "refresh"}:
            job.add_argument("--project", required=True)
        if action in {"build", "test"}:
            job.add_argument("--scheme", required=True)
            if action == "build":
                job.add_argument("--native-reload", action=argparse.BooleanOptionalAction,
                                 help="Require or disable native reload. Simulator Debug builds enable it by default.")
                job.add_argument("--make-app", help="Use the project's Make workflow and provide its .app product name")
        elif action == "refresh":
            job.add_argument("--expect", help="A literal string expected in the current accessibility outline")
            job.add_argument("--appear", help="Accessibility ID that must be present after refreshing")
            job.add_argument("--disappear", help="Accessibility ID that must be absent after refreshing")
            job.add_argument("--preserve", help="Accessibility ID that must keep its content and position")
            job.add_argument("--invalidate", help="Post the app's existing layout cache invalidation notification")
            job.add_argument("--hot-only", action="store_true", help="Keep the current process if patches cannot be applied")
        elif action == "e2e":
            job.add_argument("--bundle-id", required=True)
            job.add_argument("files", nargs="+")
        elif action == "workflow":
            add_workflow_arguments(job)
            job.add_argument("--bundle-id", help="Installed app for upstream .e2e.ts tests")
            job.add_argument("--failures-only", action="store_true", help="Capture UI and screenshots only on failure")
        else:
            job.add_argument("--module", default="app")
            job.add_argument("--variant", default="debug")
            job.add_argument("--package", required=action == "android-build", default="")
    matrix = jobs.add_parser("matrix", help="Build, install and test on multiple devices with one report")
    add_workflow_arguments(matrix)
    targets = matrix.add_mutually_exclusive_group(required=True)
    targets.add_argument("--device", action="append", help="Device ID with a prepared app. Repeat to add devices.")
    targets.add_argument("--targets", type=Path, help="JSON array of target specs with optional build or install fields")
    matrix.add_argument("--parallelism", type=int, default=4, help="Maximum simultaneous device jobs")
    matrix.add_argument("--screenshots", action="store_true", help="Capture UI and screenshots on successful steps too")
    args = parser.parse_args()
    if args.action in {"workflow", "matrix"}:
        args.parameters = {}
        for assignment in args.param:
            key, sep, value = assignment.partition("=")
            if not sep or not key or key in args.parameters:
                parser.error("Supply unique --param NAME=VALUE assignments")
            args.parameters[key] = value
    if args.action == "matrix":
        from device_matrix import execute_matrix
        from server import close_controls, leases, queues, run
        targets = json.loads(args.targets.read_text()) if args.targets else [{"device": device} for device in args.device]
        if not isinstance(targets, list):
            parser.error("--targets must contain a JSON array of devices")
        return await execute_matrix(run, leases, queues, close_controls, args.path, targets,
                                    params=args.parameters, screenshots=args.screenshots, recording=args.recording,
                                    device_logs=args.device_logs, planner=args.planner, parallelism=args.parallelism)
    if not 0 <= args.hold_on_failure <= 86400:
        parser.error("hold-on-failure must be between 0 and 86400 seconds")
    devices = [canonical_device(value) for value in args.device]
    if len(devices) == 1:
        return await run_on_device(args, devices[0])
    if args.action != "workflow" or len(set(devices)) != len(devices):
        parser.error("Multiple targets require workflow and distinct device IDs")
    results = await asyncio.gather(*(run_on_device(args, d) for d in devices), return_exceptions=True)
    runs = []
    for device, result in zip(devices, results):
        if isinstance(result, Exception):
            runs.append({"device": device, "status": "failed", "error": str(result)})
        elif isinstance(result, BaseException):
            raise result
        else:
            runs.append(result)
    return {"status": "passed" if all(r["status"] == "passed" for r in runs) else "failed", "runs": runs}


async def run_on_device(args, device):
    from server import (claim_device, release_device, build_and_run, build_and_run_with_make, run_xcode_tests,
                        refresh_native_preview, run, leases, queues)
    from workflows import workflow, android, e2e
    await claim_device(device)
    try:
        if args.action == "build":
            if args.make_app:
                return await build_and_run_with_make(device, args.project, args.scheme, args.make_app)
            return await build_and_run(device, args.project, args.scheme, native_reload=args.native_reload)
        if args.action == "refresh":
            return await refresh_native_preview(device, args.expect, not args.hot_only,
                                                appear=args.appear, disappear=args.disappear, preserve=args.preserve,
                                                invalidate=args.invalidate)
        if args.action == "test":
            return await run_xcode_tests(device, args.project, args.scheme)
        async with queues[device]:
            leases.require(device)
            if args.action == "e2e":
                return await e2e(run, device, args.project, args.files, args.bundle_id)
            if args.action == "workflow":
                return await workflow(run, device, args.path, screenshots=not args.failures_only,
                                      recording=args.recording, device_logs=args.device_logs, planner=args.planner, params=args.parameters, bundle_id=args.bundle_id)
            return await android(run, device, args.project, args.module, args.variant, args.package,
                                 test=args.action == "android-test")
    except Exception as error:
        if args.hold_on_failure:
            print(f"{error}\nHolding {device} for {args.hold_on_failure}s", file=sys.stderr, flush=True)
            from holds import wait_for_takeover
            await wait_for_takeover(device, args.hold_on_failure)
        raise
    finally:
        await release_device(device)


if __name__ == "__main__":
    try:
        result = asyncio.run(main())
        print(json.dumps(result, ensure_ascii=False))
        if result.get("status") == "failed":
            sys.exit(1)
    except (OSError, ValueError, TimeoutError) as error:
        print(json.dumps({"error": str(error) or "Operation timed out"}, ensure_ascii=False), file=sys.stderr)
        sys.exit(1)
