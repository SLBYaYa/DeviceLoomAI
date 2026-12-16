import json
from pathlib import Path
import sys
import unittest
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import fold_device


DUO = "F6F26896-9C0D-46A0-B90A-2A89B4369111"


def panel(outer, state):
    return {"displayId": 1 if outer else 3, "primary": outer, "backlightState": state,
            "currentOrientation": "rot0"}


class FoldPostureTests(unittest.IsolatedAsyncioTestCase):
    async def test_closed_hinge_with_inner_display_retries_from_open(self):
        operations = []
        outer_on, inner_on = panel(True, "activeOn"), panel(False, "activeOn")
        outer_off, inner_off = panel(True, "off"), panel(False, "off")
        reopened = False
        closed = False

        async def guest(device, *args):
            nonlocal reopened, closed
            operations.append(args)
            if args == ("fold-confirm", "closed"):
                raise ValueError("Hinge change dispatched, but angle and lit panel did not settle in closed; last angle 0.0")
            if args == ("set", "open"):
                reopened = True
            if args == ("set", "closed"):
                self.assertTrue(reopened, "A second 0° input cannot repair an already closed hinge")
                closed = True
            if args[0] == "hinge":
                return json.dumps({"angleDegrees": 180 if reopened and not closed else 0, "angleValid": True})
            if args == ("panels",):
                return json.dumps({"displays": [outer_on, inner_off] if closed else [outer_off, inner_on]})
            return ""

        with patch.object(fold_device, "guest", side_effect=guest):
            result = await fold_device.ios_fold(DUO, "closed")
        self.assertEqual(result["activePanel"], outer_on)
        self.assertEqual([op for op in operations if op[0] == "set"], [("set", "open"), ("set", "closed")])

    async def test_portrait_only_app_accepts_physical_rotation(self):
        outer, inner = panel(True, "off"), panel(False, "activeOn")

        async def device_command(*args, **kwargs):
            if "displays" in args:
                return json.dumps({"result": {"displays": [outer, inner]}})
            self.assertIn("portraitUpsideDown", args)
            return json.dumps({"result": {"deviceOrientation": "portraitUpsideDown"}})

        with patch.object(fold_device, "output", side_effect=device_command), patch.object(
            fold_device, "guest", new=AsyncMock(side_effect=ValueError("The lit panel did not confirm landscape-left."))
        ):
            result = await fold_device.orient(DUO, "landscape-left")
        self.assertEqual(result["orientation"], "landscape-left")
        self.assertEqual(result["activePanel"]["currentOrientation"], "rot0")
