import asyncio
from pathlib import Path
import sys
import unittest
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
from interactive_observation import interact


DEVICE = "9A700C43-9448-4E1B-A90F-209C38F32B34"
BEFORE = {"appPackage": "dev.fixture", "entries": [{"label": "Open", "role": "Button"}]}
AFTER = {"appPackage": "dev.fixture", "entries": [{"label": "Complete", "role": "StaticText"}]}


class InteractiveObservationTests(unittest.IsolatedAsyncioTestCase):
    async def test_one_action_returns_expected_target_and_delta(self):
        with patch("interactive_observation.ui", AsyncMock(side_effect=[BEFORE, AFTER])), \
             patch("interactive_observation.execute", AsyncMock()) as execute:
            result = await interact(None, DEVICE, {"action": "tap", "predicate": {"text": "Open"}},
                                    until={"text": "Complete"}, timeout_ms=500)
        execute.assert_awaited_once()
        self.assertEqual(result["status"], "expected")
        self.assertEqual(result["added"][0]["label"], "Complete")
        self.assertEqual(result["removed"][0]["label"], "Open")

    async def test_read_failure_does_not_replay_completed_action(self):
        async def slow_read(*_):
            await asyncio.sleep(2)

        observations = AsyncMock(side_effect=[BEFORE, TimeoutError("screen stalled")])
        with patch("interactive_observation.ui", observations), \
             patch("interactive_observation.execute", AsyncMock()) as execute:
            result = await interact(None, DEVICE, {"action": "press_key", "key": "home"}, timeout_ms=150)
        execute.assert_awaited_once()
        self.assertTrue(result["action_executed"])
        self.assertEqual(result["status"], "observation_timeout")

    async def test_preflight_rejects_noninteractive_actions(self):
        with patch("interactive_observation.ui", AsyncMock()) as ui:
            with self.assertRaisesRegex(ValueError, "interactive"):
                await interact(None, DEVICE, {"action": "open_link", "url": "https://example.test"})
        ui.assert_not_called()
