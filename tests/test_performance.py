import asyncio
import csv
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
from device_backend import tool_path
from performance import android_battery, android_frames, frame_report, ios_battery
from video_diagnostics import analyze, snapshot


class AndroidMetricsTests(unittest.TestCase):
    def test_incomplete_draws_and_virtual_gpu_sentinels_are_excluded(self):
        dump = """Uptime: 1100 Realtime: 1130
Window: org.example/Main (visibility=0)
---PROFILEDATA---
Flags,IntendedVsync,FrameDeadline,FrameCompleted,
0,1000000000,1016000000,1010000000,
0,1010000000,1026000000,1040000000,
0,1050000000,1066000000,8611200803972022272,
1,1050000000,1066000000,1060000000,
0,1070000000,1086000000,0,
---PROFILEDATA---
"""
        frames = list(android_frames(dump))
        self.assertEqual([entry["duration_ms"] for entry in frames], [10.0, 30.0])
        summary, = frame_report(frames, 2.0)
        self.assertEqual(summary["window"], "org.example/Main")
        self.assertEqual(summary["observed_hwui_fps"], 1)
        self.assertEqual(summary["median_ms"], 20)
        self.assertEqual(summary["p95_ms"], 30)
        self.assertEqual(summary["missed_deadlines"], 1)

    def test_battery_uses_measured_current_and_voltage(self):
        report = """level: 5
scale: 10
status: 3
voltage: 4000
temperature: 231
Max charging current: 2000000
"""
        sample = android_battery(report)
        self.assertEqual((sample["level_percent"], sample["temperature_c"]), (50, 23.1))
        self.assertIsNone(sample["battery_terminal_watts"])
        sample = android_battery(report + "sys_current_now: -200000\n")
        self.assertEqual(sample["current_ua"], -200000)
        self.assertEqual(sample["battery_terminal_watts"], 0.8)
        self.assertEqual(android_battery(report + "sys_power_now: -750000")["battery_terminal_watts"], 0.75)
        self.assertEqual(ios_battery({"level": 0.5, "state": 2}), {"level_percent": 50, "status": "charging"})
        self.assertIsNone(ios_battery({"level": -1})["level_percent"])


async def subprocess_run(*args, timeout=30):
    process = await asyncio.create_subprocess_exec(*args, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    stdout, stderr = await asyncio.wait_for(process.communicate(), timeout)
    if process.returncode:
        raise ValueError(stderr.decode())
    return stdout


@unittest.skipUnless(tool_path("ffmpeg") and tool_path("ffprobe"), "FFmpeg unavailable")
class VideoTests(unittest.IsolatedAsyncioTestCase):
    async def test_decoded_color_transition_and_exact_frame_selection(self):
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, SIMGRID_RUNS=folder):
            source = Path(folder) / "change.mp4"
            await subprocess_run(
                tool_path("ffmpeg"), "-v", "error", "-f", "lavfi", "-i", "color=red:s=64x64:r=4:d=1",
                "-f", "lavfi", "-i", "color=blue:s=64x64:r=4:d=1", "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0",
                "-c:v", "mpeg4", str(source),
            )
            result = await analyze(subprocess_run, str(source), 0.25, 2, 1.0, 0.75)
            self.assertEqual(result["frame_count"], 7)
            self.assertEqual(result["changed_frames"], 1)
            self.assertEqual(result["marker_to_next_change_ms"], 250)
            directory = Path(result["directory"])
            segment, = json.loads((directory / "transitions.json").read_text())
            self.assertEqual(segment["first_frame"], 3)
            with (directory / "frames.csv").open() as file:
                self.assertEqual(len(list(csv.DictReader(file))), 7)
            red = await snapshot(subprocess_run, source, 2, 0.25)
            blue = await snapshot(subprocess_run, source, 3, 0.25)
            self.assertTrue(blue.startswith(b"\x89PNG"))
            self.assertNotEqual(red, blue)
            with self.assertRaisesRegex(ValueError, "exceeds"):
                await snapshot(subprocess_run, source, 8, 0.25)
