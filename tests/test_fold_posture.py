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
    async def test_combined_hinge_action_never_redispatches_on_ambiguous_failure(self):
        verified = {"pose": "half-open", "angleDegrees": 130, "activePanel": panel(False, "activeOn")}
        with patch.object(fold_device, "guest", new=AsyncMock(return_value=json.dumps(verified))) as command:
            self.assertEqual(await fold_device.ios_fold(DUO, "half-open"), {"device": DUO, **verified})
            command.assert_awaited_once_with(DUO, "fold-apply", "half-open")
        with patch.object(fold_device, "guest", new=AsyncMock(side_effect=ValueError("interrupted"))) as command:
            with self.assertRaisesRegex(ValueError, "interrupted"):
                await fold_device.ios_fold(DUO, "open")
            command.assert_awaited_once_with(DUO, "fold-apply", "open")

    async def test_older_helper_falls_back_only_on_usage_error(self):
        old_helper = ValueError("Usage: fold-helper set ...")
        with patch.object(fold_device, "guest", new=AsyncMock(side_effect=[old_helper, ""])) as command, \
             patch.object(fold_device, "panels", new=AsyncMock()), \
             patch.object(fold_device, "confirm_fold", new=AsyncMock()) as confirm:
            await fold_device.ios_fold(DUO, "open")
            self.assertEqual([call.args for call in command.await_args_list],
                             [(DUO, "fold-apply", "open"), (DUO, "set", "open")])
            confirm.assert_awaited_once_with(DUO, "open", 14)

    async def test_missing_hinge_sample_retries_read_only(self):
        missing = ValueError("CMAngleManager delivered no hinge sample within 3 seconds")
        with patch.object(fold_device, "HELPER", Path(__file__)), patch.object(
            fold_device, "output", new=AsyncMock(side_effect=[missing, "reading", missing])
        ) as command:
            self.assertEqual(await fold_device.guest(DUO, "hinge", "180"), "reading")
            with self.assertRaisesRegex(ValueError, "delivered no hinge sample"):
                await fold_device.guest(DUO, "set", "closed")
            self.assertEqual(command.await_count, 3)

    async def test_missing_angle_requires_a_stable_cover(self):
        outer = [panel(True, "activeOn"), panel(False, "off")]
        inner = [panel(True, "off"), panel(False, "activeOn")]
        no_angle = ValueError("Hinge change dispatched, but angle and lit panel did not settle in closed; last angle nan")
        missing = ValueError("CMAngleManager delivered no hinge sample within 3 seconds")
        for second in (outer, inner):
            with patch.object(fold_device, "guest", new=AsyncMock(side_effect=[no_angle, missing])) as command, \
                 patch.object(fold_device, "panels", new=AsyncMock(side_effect=[outer, second])):
                if second == outer:
                    result = await fold_device.ios_fold(DUO, "closed")
                    self.assertEqual(result["activePanel"], outer[0])
                    self.assertNotIn("angleDegrees", result)
                    command.assert_awaited_once_with(DUO, "fold-apply", "closed")
                else:
                    with self.assertRaisesRegex(ValueError, "delivered no hinge sample"):
                        await fold_device.ios_fold(DUO, "closed")

    async def test_closed_hinge_with_inner_display_retries_from_open(self):
        operations = []
        outer_on, inner_on = panel(True, "activeOn"), panel(False, "activeOn")
        outer_off, inner_off = panel(True, "off"), panel(False, "off")
        reopened = False
        closed = False

        async def guest(device, *args):
            nonlocal reopened, closed
            operations.append(args)
            if args == ("fold-apply", "closed"):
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

    async def test_acknowledged_rotation_reaches_unhosted_inner_display(self):
        outer, inner = panel(True, "off"), panel(False, "activeOn")
        rotated = {**inner, "currentOrientation": "rot270"}
        picker = json.dumps({"result": {"deviceOrientation": "portraitUpsideDown"}})
        displays = AsyncMock(side_effect=[[outer, inner], [outer, inner], [outer, rotated]])
        with patch.object(fold_device, "device_displays", displays), patch.object(
            fold_device, "output", AsyncMock(return_value=picker)
        ), patch.object(fold_device, "guest", AsyncMock()) as command:
            result = await fold_device.orient(DUO, "landscape-left")
        command.assert_awaited_once_with(DUO, "rotate", "portrait-upside-down")
        self.assertEqual(result["activePanel"], rotated)

    async def test_skip_guest_rotation_if_locked_already_rotated_or_switched_panel(self):
        initial = [panel(True, "off"), panel(False, "activeOn")]
        for locked, current in [(True, initial), (False, [initial[0], {**initial[1], "currentOrientation": "rot270"}]),
                                (False, [panel(True, "activeOn"), panel(False, "off")])]:
            picker = json.dumps({"result": {"deviceOrientation": "portraitUpsideDown", "deviceIsOrientationLocked": locked}})
            with patch.object(fold_device, "device_displays", AsyncMock(side_effect=[initial, current])), patch.object(
                fold_device, "output", AsyncMock(return_value=picker)
            ), patch.object(fold_device, "guest", AsyncMock()) as command:
                result = await fold_device.orient(DUO, "landscape-left")
            command.assert_not_awaited()
            self.assertEqual(result["activePanel"], fold_device.lit_panel(current))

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
