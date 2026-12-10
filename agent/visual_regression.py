"""Save and compare named screenshot baselines from claimed devices."""
import asyncio
import math
import os
import re
import struct
import zlib
from tempfile import NamedTemporaryFile

from device_backend import capture
from devices import canonical_device
from run_records import Run, root, write_json
from video_diagnostics import ffmpeg


PNG = b"\x89PNG\r\n\x1a\n"
MAX_PIXELS = 16_000_000


def dimensions(data):
    if len(data) < 24 or data[:16] != PNG + b"\x00\x00\x00\x0dIHDR":
        raise ValueError("Visual comparisons require PNG screenshots")
    width, height = struct.unpack(">II", data[16:24])
    if not width or not height or width * height > MAX_PIXELS:
        raise ValueError("Screenshot dimensions exceed the 16 megapixel comparison limit")
    return width, height


def rgb_png(width, height, rgb):
    """Encode a single 8-bit RGB frame without adding a Python image dependency."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    row_size = 3 * width
    rows = (b"\0" + rgb[start:start + row_size] for start in range(0, len(rgb), row_size))
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return PNG + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b"")


def baseline_path(name, preset):
    for value in (name, preset):
        if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}", value):
            raise ValueError("Use 1–64 letters, numbers, dots, hyphens or underscores for baseline names and presets")
    return root() / ".visual-baselines" / name / f"{preset}.png"


def write_baseline(path, data, replace):
    path.parent.mkdir(parents=True, exist_ok=True)
    file = NamedTemporaryFile(dir=path.parent, suffix=".png", delete=False)
    temporary = file.name
    try:
        with file:
            file.write(data)
        if replace:
            os.replace(temporary, path)
        else:
            try:
                os.link(temporary, path)
            except FileExistsError:
                raise ValueError("Baseline already exists; choose another preset or specify replace=True") from None
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def masked_ranges(mask_rectangles, width, height):
    if len(mask_rectangles) > 32:
        raise ValueError("Provide at most 32 screenshot masks")
    for rectangle in mask_rectangles:
        if not isinstance(rectangle, (list, tuple)) or len(rectangle) != 4 or any(type(value) is not int for value in rectangle):
            raise ValueError("Masks must be pixel rectangles [x, y, width, height]")
        x, y, w, h = rectangle
        if x < 0 or y < 0 or w < 1 or h < 1 or x + w > width or y + h > height:
            raise ValueError("A mask extends outside the screenshot")
    return sorted(mask_rectangles)


def compare_rgb(baseline, current, width, height, tolerance, masks):
    rectangles = masked_ranges(masks, width, height)
    if len(baseline) != width * height * 3 or len(current) != len(baseline):
        raise ValueError("Decoded image dimensions do not match the screenshot")
    overlay = bytearray(current)
    changed = considered = 0
    left, top, right, bottom = width, height, 0, 0

    def compare_row(y, start, end):
        nonlocal changed, considered, left, top, right, bottom
        considered += end - start
        offset = y * width * 3
        span = slice(offset + 3 * start, offset + 3 * end)
        if baseline[span] == current[span]:
            return
        for x in range(start, end):
            pixel = offset + 3 * x
            if (abs(baseline[pixel] - current[pixel]) > tolerance
                or abs(baseline[pixel + 1] - current[pixel + 1]) > tolerance
                or abs(baseline[pixel + 2] - current[pixel + 2]) > tolerance):
                overlay[pixel:pixel + 3] = bytes([255, 55, 80])
                changed += 1
                left, top = min(left, x), min(top, y)
                right, bottom = max(right, x + 1), y + 1

    for y in range(height):
        start = 0
        for x, mask_y, w, h in rectangles:
            if not mask_y <= y < mask_y + h or x + w <= start:
                continue
            if x > start:
                compare_row(y, start, x)
            offset = y * width
            start = max(start, x)
            overlay[(offset + start) * 3:(offset + x + w) * 3] = bytes([48]) * ((x + w - start) * 3)
            start = x + w
        compare_row(y, start, width)
    if not considered:
        raise ValueError("Masks exclude the entire image")
    return (dict(changed_pixels=changed, compared_pixels=considered,
                 changed_fraction=changed / considered,
                 bounds=[left, top, right - left, bottom - top] if changed else None), bytes(overlay))


async def read_rgb(run, filename):
    return await run(ffmpeg("ffmpeg"), "-nostdin", "-v", "error", "-protocol_whitelist", "file,pipe",
                     "-f", "png_pipe", "-i", str(filename), "-frames:v", "1", "-pix_fmt", "rgb24",
                     "-threads", "1", "-f", "rawvideo", "pipe:1")


async def compare_baseline(run, device, name, preset, max_changed_fraction, channel_tolerance, masks):
    if not math.isfinite(max_changed_fraction) or not 0 <= max_changed_fraction <= 1:
        raise ValueError("max_changed_fraction must be in [0, 1]")
    if not 0 <= channel_tolerance <= 255:
        raise ValueError("channel_tolerance must be in [0, 255]")
    path = baseline_path(name, preset)
    if not path.is_file():
        raise ValueError("No baseline exists for that name and preset")
    baseline = path.read_bytes()
    expected = dimensions(baseline)
    current = await capture(run, device)
    actual = dimensions(current)
    record = Run("visual-regression", f"{name}/{preset}", device)
    try:
        base_file, current_file = record.path / "baseline.png", record.path / "current.png"
        base_file.write_bytes(baseline)
        current_file.write_bytes(current)
        record.data["artifacts"].update(visual_baseline=base_file.name, visual_current=current_file.name,
                                        visual_summary="comparison.json")
        result = dict(baseline_size=expected, current_size=actual, channel_tolerance=channel_tolerance,
                      max_changed_fraction=max_changed_fraction, masks=masks)
        if actual == expected:
            baseline_pixels, current_pixels = await asyncio.gather(read_rgb(run, base_file), read_rgb(run, current_file))
            pixel_result, highlight = await asyncio.to_thread(compare_rgb, baseline_pixels, current_pixels, *actual,
                                                              channel_tolerance, masks)
            result.update(pixel_result)
            diff = await asyncio.to_thread(rgb_png, *actual, highlight)
            (record.path / "diff.png").write_bytes(diff)
            record.data["artifacts"]["visual_diff"] = "diff.png"
            passed = result["changed_fraction"] <= max_changed_fraction
            error = None if passed else "The screenshot exceeds the allowed changed-pixel fraction"
        else:
            passed, error = False, "Current screenshot size differs from the baseline"
        record.data["comparison"] = result
        write_json(record.path / "comparison.json", dict(result, passed=passed, error=error))
        record.finish("passed" if passed else "failed", error)
        return record.result()
    except BaseException as exc:
        record.finish("failed", str(exc) or "Visual comparison interrupted")
        raise


def register(mcp, leases, queues, run):
    @mcp.tool()
    async def save_visual_baseline(device: str, name: str, preset: str, replace: bool = False) -> dict:
        """Save a claimed device's screenshot as the named visual baseline for a preset."""
        async with queues[canonical_device(device)]:
            target = leases.require(device)
            path = baseline_path(name, preset)
            if path.exists() and not replace:
                raise ValueError("Baseline already exists; choose another preset or specify replace=True")
            data = await capture(run, target)
            size = dimensions(data)
            write_baseline(path, data, replace)
            return {"device": target, "name": name, "preset": preset, "baseline": str(path), "size": size}

    @mcp.tool()
    async def compare_visual_baseline(device: str, name: str, preset: str, max_changed_fraction: float = 0.001,
                                      channel_tolerance: int = 8, masks: list[list[int]] | None = None) -> dict:
        """Compare a claimed device to a saved baseline and create aligned screenshot artifacts."""
        async with queues[canonical_device(device)]:
            target = leases.require(device)
            return await compare_baseline(run, target, name, preset, max_changed_fraction, channel_tolerance, masks or [])

    @mcp.tool()
    async def compare_visual_matrix(name: str, targets: list[dict], max_changed_fraction: float = 0.001,
                                    channel_tolerance: int = 8) -> dict:
        """Compare multiple claimed devices. Each target has device, preset and optional pixel masks."""
        if not 1 <= len(targets) <= 16:
            raise ValueError("Provide 1–16 visual comparison targets")
        specs = {}
        for item in targets:
            if set(item) - {"device", "preset", "masks"} or not {"device", "preset"} <= item.keys():
                raise ValueError("Each visual target requires device and preset, with optional masks")
            device = leases.require(item["device"])
            preset = item["preset"]
            baseline_path(name, preset)
            masks = item.get("masks", [])
            if not isinstance(masks, list):
                raise ValueError("Visual masks must be a list of pixel rectangles")
            if device in specs:
                raise ValueError("Each device may appear only once in the visual matrix")
            specs[device] = preset, masks

        record = Run("visual-matrix", name, None)
        slots = asyncio.Semaphore(3)

        async def compare(device, preset, masks):
            async with queues[device], slots:
                try:
                    leases.require(device)
                    result = await compare_baseline(run, device, name, preset, max_changed_fraction,
                                                    channel_tolerance, masks)
                    return {**result, "device": device, "preset": preset}
                except (OSError, TimeoutError, RuntimeError, ValueError) as exc:
                    return dict(device=device, preset=preset, status="failed", error=str(exc))

        try:
            results = await asyncio.gather(*(compare(device, *options) for device, options in specs.items()))
            record.data["results"] = results
            record.data["steps"] = [dict(name=f"{row['device']} / {row['preset']}", status=row["status"])
                                    for row in results]
            write_json(record.path / "visual-matrix.json", results)
            record.data["artifacts"]["visual_matrix"] = "visual-matrix.json"
            failed = sum(row["status"] != "passed" for row in results)
            record.finish("failed" if failed else "passed", f"{failed} visual comparisons failed" if failed else None)
            return record.result()
        except asyncio.CancelledError:
            record.finish("cancelled", "Visual matrix interrupted")
            raise
        except BaseException as exc:
            record.finish("failed", str(exc) or "Visual matrix failed")
            raise
