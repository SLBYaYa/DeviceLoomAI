from importlib.util import find_spec
from pathlib import Path
import json
import sys
import unittest
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
if find_spec("mcp"):
    import server


@unittest.skipUnless(find_spec("mcp"), "requires the agent environment")
class ManagedAndroidTests(unittest.IsolatedAsyncioTestCase):
    async def test_running_device_keeps_its_mode_without_restarting(self):
        executable = Path("/Test/DeviceLoomAI.app/Contents/MacOS/DeviceLoomAI")
        result = {"status": "ready", "profile": "fold", "device": "android:emulator-5556",
                  "mode": "low-memory", "requested_mode": "performance"}
        run = AsyncMock(return_value=json.dumps(result).encode())
        with patch.object(server.sys, "platform", "darwin"), patch.object(
            server, "managed_android_executable", return_value=executable
        ), patch.object(server, "run", run):
            response = await server.start_managed_android(show_in_workbench=False, profile="fold", mode="performance")
        self.assertEqual(response["mode"], "low-memory")
        self.assertIn("Shut it down", response["message"])
        run.assert_awaited_once_with(str(executable), "--start-managed-android", "fold", "performance", timeout=1800)

    async def test_optional_mode_reaches_cli_and_first_download(self):
        executable = Path("/Test/DeviceLoomAI.app/Contents/MacOS/DeviceLoomAI")
        for profile, mode in (("phone", "balanced"), ("fold", "performance"), ("tablet", "minimal")):
            result = {"profile": profile, "status": "approval_required"}
            run = AsyncMock(side_effect=[json.dumps(result).encode(), b""])
            with patch.object(server.sys, "platform", "darwin"), patch.object(
                server, "managed_android_executable", return_value=executable
            ), patch.object(server, "run", run):
                await server.start_managed_android(profile=profile, mode=mode)
            self.assertEqual(run.await_args_list[0].args, (str(executable), "--start-managed-android", profile, mode))
            self.assertEqual(run.await_args_list[1].args[-1],
                             f"deviceloomai://android/setup?profile={profile}&mode={mode}")

    async def test_invalid_mode_never_launches(self):
        with patch.object(server.sys, "platform", "darwin"), patch.object(server, "run", AsyncMock()) as run:
            with self.assertRaises(ValueError):
                await server.start_managed_android(mode="--wipe-data")
            run.assert_not_awaited()

    async def test_start_profiles_and_sdk_approval_use_the_same_device(self):
        executable = Path("/Test/DeviceLoomAI.app/Contents/MacOS/DeviceLoomAI")
        for profile, status in (("phone", "ready"), ("tablet", "approval_required"), ("fold", "ready")):
            payload = {"status": status}
            if profile != "phone":
                payload["profile"] = profile
            run = AsyncMock(side_effect=[json.dumps(payload).encode(), b""])
            with patch.object(server.sys, "platform", "darwin"), patch.object(
                server, "managed_android_executable", return_value=executable
            ), patch.object(server, "run", run):
                result = await server.start_managed_android(**({} if profile == "phone" else {"profile": profile}))
            self.assertEqual(result["profile"], profile)
            flag = () if profile == "phone" else (profile,)
            self.assertEqual(run.await_args_list[0].args, (str(executable), "--start-managed-android", *flag))
            page = "show" if status == "ready" else "setup"
            query = "" if profile == "phone" else "?profile=" + profile
            run.assert_awaited_with("/usr/bin/open", "-a", "/Test/DeviceLoomAI.app",
                                    f"deviceloomai://android/{page}{query}", timeout=15)

    async def test_unrecognized_profile_never_starts_a_phone(self):
        with patch.object(server.sys, "platform", "darwin"), patch.object(server, "run", AsyncMock()) as run:
            with self.assertRaises(ValueError):
                await server.start_managed_android(profile="unknown")
            run.assert_not_awaited()

    async def test_emulator_discovery_keeps_usb_and_non_managed_names(self):
        devices = [dict(kind="emulator", udid=f"android:emulator-{port}", name="SDK") for port in (5554, 5556, 5558)]
        devices.append(dict(kind="device", udid="android:ABC", name="USB"))
        run = AsyncMock(side_effect=[b"DeviceLoomAI_Android_16_tablet_12345678\nOK",
                                     b"DeviceLoomAI_Android_16_fold_12345678\nOK", b"Other_AVD\nOK"])
        with patch.object(server, "booted", AsyncMock(return_value=devices)), patch.object(
            server, "adb", return_value="adb"
        ), patch.object(server, "run", run):
            result = await server.list_devices()
        self.assertEqual(run.await_count, 3)
        self.assertEqual([d["name"] for d in result], ["Built-in Pixel Tablet", "Built-in Pixel 9 Pro Fold", "SDK", "USB"])
