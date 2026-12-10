"""Compare adjacent decoded frames using FFmpeg and their original presentation timestamps."""
import csv
import json
import math
import re
from pathlib import Path
from tempfile import TemporaryDirectory

from device_backend import tool_path
from run_records import Run, write_json


def video_path(path):
    source = Path(path).expanduser().resolve()
    if source.suffix.lower() not in {".mp4", ".mov", ".m4v"} or not source.is_file():
        raise ValueError("Provide an existing local MP4, MOV or M4V recording")
    return source


def ffmpeg(name):
    binary = tool_path(name)
    if not binary:
        raise ValueError(f"Install FFmpeg and put {name} on PATH")
    return binary


def parse_frames(output, start, threshold):
    rows = []
    for line in output.splitlines():
        match = re.match(r"frame:(\d+)\s+pts:\S+\s+pts_time:(\S+)",line)
        if match:
            rows.append({"frame":int(match[1]), "time_s":start+float(match[2])})
        elif line.startswith("lavfi.signalstats.") and rows:
            key, value = line.partition("=")[::2]
            channel = {"YDIF":"luma", "UDIF":"chroma_u", "VDIF":"chroma_v"}.get(key.rsplit(".",1)[-1])
            if channel:
                rows[-1][channel] = float(value)
    previous = None
    for row in rows:
        row["interval_ms"] = round(1000*(row["time_s"]-previous),3) if previous is not None else None
        change = 100*max(row[ch] for ch in ("luma","chroma_u","chroma_v"))/255
        row["change_percent"] = round(change,5)
        row["changed"] = previous is not None and change > threshold
        previous = row["time_s"]
    return rows


async def analyze(run, path, start, duration, threshold, marker):
    source = video_path(path)
    if not math.isfinite(start) or start < 0 or not 0 < duration <= 180 or not 0 <= threshold <= 100:
        raise ValueError("Choose a nonnegative start, 0–180 seconds and a change threshold in [0,100]")
    if marker is not None and not start <= marker < start+duration:
        raise ValueError("The event marker must be within the selected time range")
    info = json.loads(await run(ffmpeg("ffprobe"), "-v", "error", "-protocol_whitelist", "file,pipe",
                                "-select_streams","v:0", "-show_entries","stream=codec_name,width,height:format=duration",
                                "-of","json", str(source)))
    if not info.get("streams"):
        raise ValueError("No video stream in the input file")
    record = Run("video-analysis", source.name, None)
    try:
        output = await run(ffmpeg("ffmpeg"), "-nostdin","-v","error", "-ss",str(start),"-t",str(duration),
                           "-protocol_whitelist","file,pipe","-i",str(source),"-map","0:v:0","-an","-sn",
                           "-vf","scale=256:-2,format=yuv444p,signalstats,metadata=mode=print:file=-",
                           "-fps_mode","passthrough","-f","null","-",timeout=240)
        rows = parse_frames(output.decode(), start, threshold)
        if not rows:
            raise ValueError("No decoded frames in the selected time range")
        with (record.path/"frames.csv").open("w",newline="") as stream:
            writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
            writer.writeheader()
            writer.writerows(rows)
        changed = [row for row in rows if row["changed"]]
        intervals = sorted(row["interval_ms"] for row in rows[1:])
        segments = []
        for row in changed:
            if segments and row["frame"] == segments[-1]["last_frame"]+1:
                segments[-1].update(last_frame=row["frame"], last_change_s=row["time_s"])
            else:
                segments.append(dict(first_frame=row["frame"], last_frame=row["frame"], first_change_s=row["time_s"],
                                     last_change_s=row["time_s"]))
        result = {"id":record.path.name, "source":str(source),"stream":info["streams"][0],
                  "start_seconds":start,"last_frame_seconds":rows[-1]["time_s"],"threshold_percent":threshold,
                  "frame_count":len(rows),"changed_frames":len(changed),"transition_count":len(segments),
                  "p95_encoded_interval_ms":intervals[math.ceil(len(intervals)*0.95)-1] if intervals else None,
                  "largest_encoded_interval_ms":max(intervals,default=None),
                  "top_changes":[{"frame":r["frame"],"time_s":r["time_s"],"change_percent":r["change_percent"]}
                                 for r in sorted(changed,key=lambda row:-row["change_percent"])[:8]],
                  "directory":str(record.path),"frame_table":"frames.csv","transition_table":"transitions.json"}
        if marker is not None:
            following = next((row for row in changed if row["time_s"] >= marker),None)
            result.update(marker_s=marker, first_change_after_marker_s=following["time_s"] if following else None,
                          marker_to_next_change_ms=round(1000*(following["time_s"]-marker),3) if following else None)
        write_json(record.path/"transitions.json",segments)
        write_json(record.path/"analysis.json",result)
        record.data["artifacts"].update(summary="analysis.json",frames="frames.csv",transitions="transitions.json")
        record.finish("passed")
        return result
    except BaseException as exc:
        record.finish("failed",str(exc) or "Video analysis interrupted")
        raise


async def snapshot(run, path, frame, start):
    source = video_path(path)
    if not 0 <= frame <= 50000 or not math.isfinite(start) or start < 0:
        raise ValueError("Choose a frame index of 0–50000 and a nonnegative start time")
    with TemporaryDirectory() as directory:
        path = Path(directory)/"frame.png"
        await run(ffmpeg("ffmpeg"), "-nostdin","-v","error","-ss",str(start),"-protocol_whitelist","file,pipe",
                  "-i",str(source),"-map","0:v:0","-vf",f"select=eq(n\\,{frame})","-frames:v","1",
                  "-fps_mode","passthrough",str(path),timeout=120)
        if not path.is_file():
            raise ValueError("Frame index exceeds the selected video segment")
        return path.read_bytes()
