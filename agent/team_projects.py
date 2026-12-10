"""Share completed test runs through S3 or a configured SimGrid team host."""
import asyncio
import hashlib
import json
import os
import re
import shutil
import stat
from pathlib import Path, PurePosixPath
from tempfile import TemporaryDirectory
from zipfile import ZipFile, ZIP_DEFLATED
from control import STATE
import team_client
from run_archive import details, run_directory, root

LIMIT = 5 * 1024**3


def stores():
    config = STATE / "projects.json"
    return json.loads(config.read_text()) if config.is_file() else {}


def project_store(project):
    record = stores().get(project)
    if not record or not re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", record.get("bucket", "")):
        raise ValueError("Configure this project's bucket in projects.json")
    prefix = record.get("prefix", "simgrid").strip("/") + "/"
    return record["bucket"], prefix



def hosted_project(project):
    config = stores().get(project)
    return config if isinstance(config, dict) and "server" in config else None


def destination(project):
    hosted = hosted_project(project)
    return [hosted["server"], hosted["project"]] if hosted else list(project_store(project))


def archive(identifier, output):
    directory = run_directory(identifier)
    run = details(identifier)
    if run["status"] not in ("passed", "failed", "cancelled"):
        raise ValueError("Only finished runs with a run.json manifest can be shared")
    if sum(f["bytes"] for f in run["files"]) > LIMIT:
        raise ValueError("Run exceeds the 5 GiB transfer limit")
    with ZipFile(output, "w", ZIP_DEFLATED, allowZip64=True) as z:
        for item in run["files"]:
            path = directory / item["name"]
            if path.is_symlink() or not path.resolve().is_relative_to(directory):
                raise ValueError("Unexpected linked artifact")
            z.write(path, item["name"])


def extract(archive_path, destination, project):
    total = 0
    with ZipFile(archive_path) as z:
        for info in z.infolist():
            relative = PurePosixPath(info.filename)
            if relative.is_absolute() or ".." in relative.parts or "\\" in info.filename or stat.S_ISLNK(info.external_attr >> 16):
                raise ValueError("Invalid shared artifact path")
            target = (destination / relative).resolve()
            if not target.is_relative_to(destination.resolve()):
                raise ValueError("Invalid shared artifact path")
            if info.is_dir():
                continue
            total += info.file_size
            if total > LIMIT:
                raise ValueError("Extracted run exceeds 5 GiB")
            target.parent.mkdir(parents=True, exist_ok=True)
            with z.open(info) as src, target.open("xb") as dst:
                shutil.copyfileobj(src, dst)
    manifest = destination / "run.json"
    record = json.loads(manifest.read_text())
    if record.get("status") not in ("passed", "failed", "cancelled"):
        raise ValueError("Invalid completed run manifest")
    record["project"] = project
    manifest.write_text(json.dumps(record, ensure_ascii=False))


def digest(path):
    hash_ = hashlib.sha256()
    with path.open("rb") as stream:
        for part in iter(lambda: stream.read(1024*1024), b""):
            hash_.update(part)
    return hash_.hexdigest()


async def upload_run(run, project: str, run_id: str) -> dict:
    """Upload a completed run including screenshots, logs and video."""
    hosted = hosted_project(project)
    if hosted is None:
        bucket, prefix = project_store(project)
    with TemporaryDirectory() as directory:
        zip_path = Path(directory) / "run.zip"
        await asyncio.to_thread(archive, run_id, zip_path)
        key = await asyncio.to_thread(digest, zip_path)
        if hosted:
            await team_client.upload(hosted, key, zip_path)
        else:
            await run("aws", "s3", "cp", str(zip_path), f"s3://{bucket}/{prefix}{key}.zip", "--only-show-errors", timeout=1800)
        return {"project": project, "key": key, "bytes": zip_path.stat().st_size}


async def list_runs(run, project: str) -> list[dict]:
    """List uploaded runs in a configured team's store."""
    hosted = hosted_project(project)
    if hosted:
        return await team_client.request(hosted, suffix="/artifacts")
    bucket, prefix = project_store(project)
    result = json.loads(await run("aws", "s3api", "list-objects-v2", "--bucket", bucket,
                                  "--prefix", prefix, "--output", "json", timeout=120))
    rows = []
    for obj in result.get("Contents", []):
        name = obj["Key"][len(prefix):]
        if re.fullmatch(r"[a-f0-9]{64}\.zip", name):
            rows.append({"key": name[:-4], "bytes": obj["Size"], "uploaded": obj["LastModified"]})
    return rows


async def import_run(run, project: str, key: str) -> dict:
    """Download, checksum and import a shared run for browsing in the local dashboard."""
    hosted = hosted_project(project)
    if hosted is None:
        bucket, prefix = project_store(project)
    if not re.fullmatch(r"[a-f0-9]{64}", key):
        raise ValueError("Select a key from shared_runs")
    base = root()
    base.mkdir(parents=True, exist_ok=True)
    identifier = imported_id(project, key)
    target = base / identifier
    if not target.exists():
        with TemporaryDirectory(dir=base.parent) as tmp:
            zip_path = Path(tmp) / "run.zip"
            if hosted:
                await team_client.download(hosted, key, zip_path)
            else:
                name = prefix + key + ".zip"
                meta = json.loads(await run("aws", "s3api", "head-object", "--bucket", bucket, "--key", name, "--output", "json"))
                if meta["ContentLength"] > LIMIT + 16*1024**2:
                    raise ValueError("Archive exceeds transfer limit")
                await run("aws", "s3", "cp", f"s3://{bucket}/{name}", str(zip_path), "--only-show-errors", timeout=1800)
            if await asyncio.to_thread(digest, zip_path) != key:
                raise ValueError("Checksum mismatch")
            staging = Path(tmp) / "run"
            staging.mkdir()
            await asyncio.to_thread(extract, zip_path, staging, project)
            try:
                staging.rename(target)
            except OSError:
                if not target.is_dir():
                    raise
    return {"id": identifier, "project": project}


def imported_id(project, key):
    tag = hashlib.sha256(project.encode()).hexdigest()[:12]
    return f"shared-{tag}-{key}"


def register(mcp, leases, queues, run):
    @mcp.tool()
    def shared_projects() -> list[str]:
        """List project stores configured by the machine owner."""
        return sorted(stores())

    @mcp.tool()
    async def share_run(project: str, run_id: str) -> dict:
        """Upload a completed run including its artifacts to the configured team storage."""
        return await upload_run(run, project, run_id)

    @mcp.tool()
    async def shared_runs(project: str) -> list[dict]:
        """List uploaded runs in a configured team's store."""
        return await list_runs(run, project)

    @mcp.tool()
    async def import_shared_run(project: str, key: str) -> dict:
        """Download, checksum and import a shared run for browsing in the local dashboard."""
        return await import_run(run, project, key)
