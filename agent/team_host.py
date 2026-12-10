"""Self-hostable SimGrid project storage with per-member access and project quotas."""
import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
from tempfile import NamedTemporaryFile

import uvicorn
from starlette.applications import Starlette
from starlette.concurrency import run_in_threadpool
from starlette.exceptions import HTTPException
from starlette.responses import FileResponse, JSONResponse, Response
from starlette.routing import Route

ROLES = {"viewer": 1, "writer": 2, "owner": 3}
MAX_BLOB = 5 * 1024**3
PROJECT_ID = re.compile(r"[a-z0-9][a-z0-9_-]{0,63}")
DIGEST = re.compile(r"[a-f0-9]{64}")


def sha(value):
    return hashlib.sha256(value.encode()).hexdigest()


class Store:
    def __init__(self, directory):
        self.directory = directory.resolve()
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        with closing(self.db()) as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS projects(id TEXT PRIMARY KEY, quota INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS members(project TEXT, name TEXT, role TEXT, credential TEXT UNIQUE,
                    PRIMARY KEY(project, name), FOREIGN KEY(project) REFERENCES projects(id));
                CREATE TABLE IF NOT EXISTS artifacts(project TEXT, key TEXT, bytes INTEGER, uploaded TEXT,
                    PRIMARY KEY(project,key), FOREIGN KEY(project) REFERENCES projects(id));
            """)

    def db(self):
        db = sqlite3.connect(self.directory / "team.sqlite", timeout=20)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        return db

    def create(self, name, owner, quota):
        if not PROJECT_ID.fullmatch(name) or not owner.strip() or len(owner) > 120 or quota < 1:
            raise ValueError("Provide a project slug, owner name and positive byte quota")
        token = secrets.token_urlsafe(36)
        with closing(self.db()) as db, db:
            db.execute("INSERT INTO projects VALUES (?,?)", (name, quota))
            db.execute("INSERT INTO members VALUES (?,?,?,?)", (name, owner, "owner", sha(token)))
        return {"project":name,"member":owner,"token":token}

    def authorize(self, db, project, header, level):
        scheme, _, token = header.partition(" ")
        if scheme.lower() != "bearer" or not token:
            raise HTTPException(401, "A team member token is required")
        member = db.execute("SELECT name,role FROM members WHERE project=? AND credential=?",
                            (project,sha(token))).fetchone()
        if member is None or ROLES[member["role"]] < ROLES[level]:
            raise HTTPException(403, f"{level} access required")
        return dict(member)

    def quota(self, db, project):
        total = db.execute("SELECT quota FROM projects WHERE id=?", (project,)).fetchone()[0]
        used = db.execute("SELECT COALESCE(SUM(bytes),0) FROM artifacts WHERE project=?", (project,)).fetchone()[0]
        return total, used

    def blob(self, project, key):
        return self.directory / "artifacts" / project / (key + ".zip")

    def publish(self, project, header, key, count, staging):
        with closing(self.db()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            self.authorize(db, project, header, "writer")
            if db.execute("SELECT 1 FROM artifacts WHERE project=? AND key=?", (project,key)).fetchone():
                return False
            quota, used = self.quota(db, project)
            if used + count > quota:
                raise HTTPException(413, "Project storage quota exceeded")
            destination = self.blob(project, key)
            destination.parent.mkdir(parents=True, exist_ok=True)
            os.replace(staging, destination)
            db.execute("INSERT INTO artifacts VALUES (?,?,?,strftime('%Y-%m-%dT%H:%M:%SZ','now'))",
                       (project,key,count))
            return True


def make_app(directory):
    store = Store(directory)

    async def project(request):
        name = request.path_params["project"]
        header = request.headers.get("authorization", "")
        if not PROJECT_ID.fullmatch(name):
            raise HTTPException(404, "Project not found")
        endpoint = request.path_params.get("endpoint", "")
        if endpoint == "artifacts":
            with closing(store.db()) as db:
                store.authorize(db, name, header, "viewer")
                return JSONResponse([dict(r) for r in db.execute(
                    "SELECT key,bytes,uploaded FROM artifacts WHERE project=? ORDER BY uploaded DESC", (name,))])

        if endpoint == "members":
            body = await request.json() if request.method != "GET" else None
            with closing(store.db()) as db, db:
                if request.method != "GET":
                    db.execute("BEGIN IMMEDIATE")
                owner = store.authorize(db,name,header,"owner")
                if request.method == "GET":
                    return JSONResponse([dict(r) for r in db.execute(
                        "SELECT name,role FROM members WHERE project=? ORDER BY name", (name,))])
                if not isinstance(body, dict):
                    raise HTTPException(400, "Expected a JSON object")
                member = body.get("member", "").strip()
                if not member or len(member) > 120:
                    raise HTTPException(400, "Provide a member name")
                if member == owner["name"]:
                    raise HTTPException(409, "An owner cannot change or remove their own membership here")
                existing = db.execute("SELECT role FROM members WHERE project=? AND name=?", (name,member)).fetchone()
                if request.method == "DELETE":
                    if existing and existing["role"] == "owner":
                        raise HTTPException(409, "Use the host administrator to manage owners")
                    db.execute("DELETE FROM members WHERE project=? AND name=?", (name,member))
                    return Response(status_code=204)
                role = body.get("role")
                if role not in {"viewer","writer"} or existing and existing["role"] == "owner":
                    raise HTTPException(400, "Choose viewer or writer access for a non-owner member")
                if existing and body.get("rotate") is not True:
                    db.execute("UPDATE members SET role=? WHERE project=? AND name=?", (role,name,member))
                    return JSONResponse({"name":member,"role":role})
                token = secrets.token_urlsafe(36)
                db.execute("INSERT OR REPLACE INTO members VALUES (?,?,?,?)", (name,member,role,sha(token)))
                return JSONResponse({"name":member,"role":role,"token":token}, status_code=201)

        if endpoint:
            raise HTTPException(404, "Unknown route")
        quota_update = await request.json() if request.method == "PATCH" else None
        if request.method == "PATCH" and not isinstance(quota_update, dict):
            raise HTTPException(400, "Expected a JSON quota object")
        with closing(store.db()) as db, db:
            if quota_update is not None:
                db.execute("BEGIN IMMEDIATE")
            member = store.authorize(db,name,header,"owner" if quota_update is not None else "viewer")
            quota, used = store.quota(db,name)
            if quota_update is not None:
                quota = quota_update.get("quota_bytes")
                if type(quota) is not int or not 1 <= quota <= 2**53-1 or quota < used:
                    raise HTTPException(400, "Quota must be a positive integer at least as large as current usage")
                db.execute("UPDATE projects SET quota=? WHERE id=?", (quota,name))
            return JSONResponse({"project":name,"member":member["name"],"role":member["role"],
                                 "quota_bytes":quota,"used_bytes":used})

    async def artifact(request):
        project = request.path_params["project"]
        key = request.path_params["key"]
        header = request.headers.get("authorization", "")
        if not PROJECT_ID.fullmatch(project) or not DIGEST.fullmatch(key):
            raise HTTPException(404, "Artifact not found")
        writing = request.method == "PUT"
        with closing(store.db()) as db:
            store.authorize(db,project,header,"writer" if writing else "viewer")
            row = db.execute("SELECT bytes FROM artifacts WHERE project=? AND key=?", (project,key)).fetchone()
            quota, used = store.quota(db,project)
        if not writing:
            path = store.blob(project,key)
            if row is None or not path.is_file():
                raise HTTPException(404, "Artifact not found")
            return FileResponse(path, filename=key+".zip", media_type="application/zip")
        if row:
            return JSONResponse({"created":False,"key":key})
        limit = min(MAX_BLOB, quota - used)
        if limit <= 0:
            raise HTTPException(413, "Project storage quota exceeded")
        try:
            content_length = int(request.headers.get("content-length","0"))
        except ValueError as exc:
            raise HTTPException(400, "Invalid Content-Length") from exc
        if content_length < 0 or content_length > limit:
            raise HTTPException(413, "Project storage quota exceeded")
        with NamedTemporaryFile(dir=store.directory, delete=False) as out:
            staging = Path(out.name)
            try:
                digest = hashlib.sha256()
                count = 0
                async for chunk in request.stream():
                    count += len(chunk)
                    if count > limit:
                        raise HTTPException(413, "Project storage quota exceeded")
                    digest.update(chunk)
                    await run_in_threadpool(out.write, chunk)
                if digest.hexdigest() != key or count == 0:
                    raise HTTPException(422, "Artifact checksum mismatch")
                await run_in_threadpool(out.flush)
                await run_in_threadpool(os.fsync, out.fileno())
                out.close()
                created = await run_in_threadpool(store.publish, project, header, key, count, staging)
            finally:
                staging.unlink(missing_ok=True)
        return JSONResponse({"created":created,"key":key}, status_code=201 if created else 200)

    async def error(request, exc):
        return JSONResponse({"error":exc.detail}, status_code=exc.status_code)

    async def invalid_json(request, exc):
        return JSONResponse({"error": "Expected valid JSON"}, status_code=400)

    return Starlette(routes=[
        Route("/v1/projects/{project}/artifacts/{key}", artifact, methods=["GET","PUT"]),
        Route("/v1/projects/{project}/{endpoint}", project, methods=["GET","POST","DELETE"]),
        Route("/v1/projects/{project}", project, methods=["GET","PATCH"]),
    ], exception_handlers={HTTPException:error,json.JSONDecodeError:invalid_json})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, required=True)
    sub = parser.add_subparsers(dest="action", required=True)
    init = sub.add_parser("create")
    init.add_argument("project")
    init.add_argument("owner")
    init.add_argument("--quota-mib", type=int, default=5120)
    serve = sub.add_parser("serve")
    serve.add_argument("--port", type=int, default=8841)
    cmd = parser.parse_args()
    if cmd.action == "create":
        print(json.dumps(Store(cmd.directory).create(cmd.project, cmd.owner, cmd.quota_mib * 1024**2), ensure_ascii=False))
    else:
        uvicorn.run(make_app(cmd.directory), host="127.0.0.1", port=cmd.port, access_log=False)
