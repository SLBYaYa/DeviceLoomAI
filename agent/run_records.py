"""Durable, atomically published run metadata and CI reports."""
import json
import os
import time
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from pathlib import Path
from tempfile import mkdtemp
from uuid import uuid4


def root():
    configured = os.environ.get("SIMGRID_RUNS")
    return Path(configured).expanduser().resolve() if configured else Path.home() / "Library/Developer/SimGrid/Runs"


def timestamp():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


def write_json(path, value):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(value, ensure_ascii=False, indent=2), encoding="utf-8")
    temporary.replace(path)


class RunFailure(ValueError):
    """A failed operation with its persisted evidence available to callers."""

    def __init__(self, message, record):
        super().__init__(message)
        self.run_result = record.result()


class Run:
    def __init__(self, kind, name, device):
        directory = root()
        directory.mkdir(parents=True, exist_ok=True)
        self.path = Path(mkdtemp(prefix=kind + "-", dir=directory))
        self.start = time.monotonic()
        self.data = dict(id=self.path.name, kind=kind, name=name, device=device, status="running",
                         started_at=timestamp(), finished_at=None, duration_ms=0, steps=[], artifacts={})
        project = os.environ.get("SIMGRID_PROJECT")
        if project:
            self.data["project"] = project
        self.save()

    def save(self):
        self.data["duration_ms"] = round((time.monotonic() - self.start) * 1000)
        write_json(self.path / "run.json", self.data)

    def finish(self, status, error=None):
        self.data.update(status=status, finished_at=timestamp())
        if error:
            self.data["error"] = str(error)
        self.data["duration_ms"] = round((time.monotonic() - self.start) * 1000)
        # Native XCTest/Maestro reports remain available alongside this outer invocation result.
        failures = int(status != "passed")
        suite = ET.Element("testsuite", name=self.data["kind"], tests="1", failures=str(failures))
        case = ET.SubElement(suite, "testcase", name=self.data["name"], time=str(self.data["duration_ms"] / 1000))
        if failures:
            ET.SubElement(case, "failure", message=status).text = str(error or status)
        ET.ElementTree(suite).write(self.path / "junit.xml", encoding="utf-8", xml_declaration=True)
        allure = self.path / "allure-results"
        allure.mkdir(exist_ok=True)
        uid = str(uuid4())
        def millis(value):
            return int(datetime.fromisoformat(value).timestamp() * 1000)
        write_json(allure / (uid + "-result.json"), dict(
            uuid=uid, name=self.data["name"], fullName=self.data["name"],
            status="skipped" if status == "cancelled" else status,
            start=millis(self.data["started_at"]), stop=millis(self.data["finished_at"]),
            statusDetails={"message": str(error or "")},
            steps=[dict(name=s["name"], status=s["status"]) for s in self.data["steps"]],
        ))
        self.data["artifacts"].update(junit="junit.xml", allure="allure-results")
        self.save()

    def result(self):
        return {**self.data, "directory": str(self.path)}
