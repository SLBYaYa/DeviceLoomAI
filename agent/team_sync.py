"""Automatically transfer finished, explicitly assigned project runs."""
import argparse
import asyncio
from contextlib import closing
import json
import logging
import sqlite3
import time

from control import STATE
from run_archive import history, root
from team_projects import imported_id, import_run, list_runs, destination, stores, upload_run

DONE = {"passed", "failed", "cancelled"}
MAX_TRANSFERS = 12


def projects(update=None):
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    with closing(sqlite3.connect(STATE / "projects.db", timeout=10)) as db:
        db.execute("CREATE TABLE IF NOT EXISTS labels (run TEXT PRIMARY KEY, project TEXT NOT NULL)")
        if update:
            with db:
                db.execute("INSERT OR REPLACE INTO labels VALUES (?,?)", update)
        return dict(db.execute("SELECT run, project FROM labels"))


def database():
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    db = sqlite3.connect(STATE / "team-sync.db", timeout=10)
    db.execute("""CREATE TABLE IF NOT EXISTS uploads (
        destination TEXT, run TEXT, digest TEXT, PRIMARY KEY (destination, run))""")
    db.execute("""CREATE TABLE IF NOT EXISTS status (
        project TEXT PRIMARY KEY, updated REAL, payload TEXT)""")
    return db


def uploaded(destination):
    with closing(database()) as db:
        return dict(db.execute("SELECT run, digest FROM uploads WHERE destination=?", (destination,)))


def remember(destination, run_id, digest):
    with closing(database()) as db, db:
        db.execute("INSERT OR REPLACE INTO uploads VALUES (?,?,?)", (destination, run_id, digest))


def report(project, result):
    with closing(database()) as db, db:
        db.execute("INSERT OR REPLACE INTO status VALUES (?,?,?)", (project, time.time(), json.dumps(result)))


def snapshot():
    configured = stores()
    with closing(database()) as db:
        data = {project: dict(json.loads(payload), updated=updated)
                for project, updated, payload in db.execute("SELECT project, updated, payload FROM status")}
    return {name: dict(data.get(name, {}), push=prefs.get("auto_upload") is True, pull=prefs.get("auto_import") is True)
            for name, prefs in configured.items() if isinstance(prefs, dict)}


async def sync_project(run, project, preferences, records, labels):
    result = {"uploaded": 0, "imported": 0, "errors": []}
    target = json.dumps([project, *destination(project), str(root())])
    sent = await asyncio.to_thread(uploaded, target)
    if preferences.get("auto_upload") is True:
        pending = [row for row in records if row["status"] in DONE and row["id"] not in sent
                   and not row["id"].startswith("shared-") and labels.get(row["id"], row.get("project")) == project]
        for row in pending[:MAX_TRANSFERS]:
            identifier = row["id"]
            try:
                uploaded_run = await upload_run(run, project, identifier)
                await asyncio.to_thread(remember, target, identifier, uploaded_run["key"])
                sent[identifier] = uploaded_run["key"]
                result["uploaded"] += 1
            except (OSError, ValueError, TimeoutError) as exc:
                result["errors"].append(f"{identifier}: {exc}")
    if preferences.get("auto_import") is True:
        already_here = set(sent.values())
        available = await list_runs(run, project)
        pending = [row for row in sorted(available, key=lambda row: row["uploaded"], reverse=True)
                   if row["key"] not in already_here and not (root() / imported_id(project, row["key"])).is_dir()]
        for row in pending[:MAX_TRANSFERS]:
            try:
                await import_run(run, project, row["key"])
                result["imported"] += 1
            except (OSError, ValueError, TimeoutError) as exc:
                result["errors"].append(f"{row['key'][:12]}: {exc}")
    return result


async def sync_once(run, selected_project=None, *, upload_only=False):
    enabled = {name: dict(prefs, auto_import=False) if upload_only else prefs
               for name, prefs in stores().items() if isinstance(prefs, dict)
               and (not selected_project or name == selected_project)
               and (prefs.get("auto_upload") is True or (not upload_only and prefs.get("auto_import") is True))}
    if not enabled:
        return {}
    records, labels = await asyncio.gather(asyncio.to_thread(history), asyncio.to_thread(projects))
    results = {}
    for project, prefs in enabled.items():
        try:
            result = await sync_project(run, project, prefs, records, labels)
        except (OSError, ValueError, TimeoutError) as exc:
            result = {"errors": [str(exc)]}
        results[project] = result
        await asyncio.to_thread(report, project, result)
    return results


async def poll(run, interval=60):
    while True:
        try:
            await sync_once(run)
        except (OSError, ValueError, sqlite3.Error):
            logging.exception("Team sync could not read local state")
        await asyncio.sleep(interval)


if __name__ == "__main__":
    from server import run
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--watch", action="store_true")
    parser.add_argument("--project", help="Synchronize only the named project")
    parser.add_argument("--upload-only", action="store_true")
    options = parser.parse_args()
    if options.project:
        entry = stores().get(options.project)
        if not isinstance(entry, dict):
            parser.error("Project not configured in projects.json")
        if options.upload_only and entry.get("auto_upload") is not True:
            parser.error("Project automatic uploads are disabled")
    if options.watch:
        if options.project or options.upload_only:
            parser.error("--watch uses the project configuration and cannot be scoped with one-shot flags")
        asyncio.run(poll(run))
    else:
        result = asyncio.run(sync_once(run, options.project, upload_only=options.upload_only))
        print(json.dumps(result, ensure_ascii=False))
        raise SystemExit(int(any(item.get("errors") for item in result.values())))
