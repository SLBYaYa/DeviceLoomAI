"""User-requested distribution jobs for existing signed apps or configured remote CI."""
from pathlib import Path
import re
from typing import Literal
from run_records import Run
from workflow_runners import logged_command
from workflows import tracked


def file_with_suffix(value, suffix):
    path = Path(value).expanduser().resolve()
    if path.suffix.lower() != suffix or not path.is_file():
        raise ValueError(f"Provide an existing {suffix} file")
    return path


def register(mcp, leases, queues, run):
    async def job(kind, name, command, cwd):
        record = Run(kind, name, "")
        record.data["project"] = str(cwd)
        record.data["artifacts"]["log"] = "runner.log"
        return await tracked(run, record, lambda: logged_command(command, record.path / "runner.log", cwd=cwd,
                                                                  env={"FASTLANE_SKIP_UPDATE_CHECK": "1", "CI": "1"}))

    @mcp.tool()
    async def upload_testflight(ipa: str, api_key_json: str) -> dict:
        """Upload an existing signed IPA to App Store Connect for TestFlight. Requires an authorized fastlane key file."""
        artifact = file_with_suffix(ipa, ".ipa")
        key = file_with_suffix(api_key_json, ".json")
        return await job("testflight", artifact.name, ["fastlane", "pilot", "upload", "--ipa", artifact,
                         "--api_key_path", key, "--skip_submission", "--skip_waiting_for_build_processing"], artifact.parent)

    @mcp.tool()
    async def upload_play_bundle(aab: str, package: str, service_account_json: str, track: str) -> dict:
        """Upload a signed Android bundle to the explicitly named Google Play track."""
        bundle = file_with_suffix(aab, ".aab")
        key = file_with_suffix(service_account_json, ".json")
        if not re.fullmatch(r"[\w]+(?:\.[\w]+)+", package) or not re.fullmatch(r"[\w.-]+", track) or track.startswith("-"):
            raise ValueError("Provide the app's package and destination track")
        return await job("google-play", bundle.name, ["fastlane", "supply", "--aab", bundle, "--json_key", key,
                         "--package_name", package, "--track", track, "--skip_upload_metadata",
                         "--skip_upload_images", "--skip_upload_screenshots", "--skip_upload_changelogs"], bundle.parent)

    @mcp.tool()
    async def remote_ios_build(project: str, provider: Literal["github", "codemagic", "bitrise"],
                               profile: str = "") -> dict:
        """Send a project snapshot (including uncommitted changes) to an already configured ios-builder CI provider."""
        directory = Path(project).expanduser().resolve()
        if not directory.is_dir():
            raise ValueError("Provide the configured project directory")
        command = ["builder", "ios", "build", "--provider", provider]
        if profile:
            if not re.fullmatch(r"[\w][\w.-]*", profile):
                raise ValueError("Invalid profile")
            command += ["--profile", profile]
        result = await job("remote-ios", directory.name, command, directory)
        result["dist"] = str(directory / "dist")
        return result
