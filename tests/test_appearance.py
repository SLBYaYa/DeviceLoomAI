import asyncio
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import appearance


class AppearanceTests(unittest.TestCase):
    def test_concurrent_writes_are_complete_and_invalid_values_are_rejected(self):
        with TemporaryDirectory() as scratch:
            directory = Path(scratch)
            self.assertEqual(appearance.load(directory), "system")
            with ThreadPoolExecutor(max_workers=3) as workers:
                list(workers.map(lambda mode: appearance.save(directory, mode), ["dark", "system", "light"] * 10))
            self.assertIn(appearance.load(directory), appearance.MODES)
            self.assertEqual([file.name for file in directory.iterdir()], ["appearance"])
            with self.assertRaises(ValueError):
                appearance.save(directory, "unknown")

    def test_dashboard_reads_shared_preference_before_first_paint(self):
        import httpx
        import dashboard

        async def check():
            with TemporaryDirectory() as scratch, patch.object(dashboard, "STATE", Path(scratch)):
                app = dashboard.make_app("qa")
                async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://localhost") as client:
                    self.assertEqual((await client.get("/api/appearance")).status_code, 401)
                    client.headers["Authorization"] = "Bearer qa"
                    self.assertEqual((await client.post("/api/appearance", json={"mode":"dark"})).json(), {"mode":"dark"})
                    self.assertEqual((Path(scratch)/"appearance").read_text().strip(), "dark")
                    self.assertIn('data-appearance="dark"', (await client.get("/?panel=agent")).text)
                    self.assertEqual((await client.post("/api/appearance", json={"mode":"invalid"})).status_code, 400)
                    (Path(scratch)/"appearance").write_text("light\n")
                    self.assertEqual((await client.get("/api/appearance")).json(), {"mode":"light"})
        asyncio.run(check())
