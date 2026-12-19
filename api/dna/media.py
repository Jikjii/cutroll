"""Bounded reference ingest and deterministic FFmpeg measurements."""

import json
import os
import re
import signal
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

from fastapi import HTTPException

MAX_SECONDS = 60
DOWNLOAD_ERROR = (
    "TikTok blocked the request or the videos are unavailable. "
    "Save a TikTok as an .mp4 and import it from Photos."
)
HANDLE = r"@[a-zA-Z0-9_.]{1,24}"


def tiktok_source(value: str) -> tuple[str, str | None]:
    value = value.strip()
    if re.fullmatch(HANDLE, value):
        return "https://www.tiktok.com/" + value, value
    # Rebuild canonical URLs without tracking parameters, credentials or ports.
    url = re.split(r"[?#]", value)[0].rstrip("/")
    match = re.fullmatch(
        rf"https://(?:www\.|m\.)?tiktok\.com/({HANDLE})(/video/[0-9]+)?", url
    )
    if match:
        return "https://www.tiktok.com/" + match[1] + (match[2] or ""), match[1]
    if re.fullmatch(r"https://(?:(?:vm|vt)\.tiktok\.com/|www\.tiktok\.com/t/)\w+", url):
        return url + "/", None
    raise HTTPException(422, "Paste a TikTok @handle or a TikTok video link.")


def download(url: str, directory: Path) -> list[Path]:
    args = [
        sys.executable, "-m", "yt_dlp", "--ignore-config", "--no-cache-dir", "--quiet",
        "--socket-timeout", "6", "--retries", "0", "--extractor-retries", "0",
        "--playlist-end", "3", "--lazy-playlist", "--download-sections", f"*0-{MAX_SECONDS}",
        "--format", "best[ext=mp4][height<=480]/worst[ext=mp4]",
        "--output", "%(autonumber)s.%(ext)s", "--", url,
    ]
    # yt-dlp spawns ffmpeg to fetch a time range. Kill the process group on Render.
    with subprocess.Popen(args, cwd=directory, start_new_session=os.name == "posix",
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as process:
        try:
            status = process.wait(timeout=30)
        except subprocess.TimeoutExpired as exc:
            if os.name == "posix":
                os.killpg(process.pid, signal.SIGKILL)
            else:
                process.kill()
            raise HTTPException(422, DOWNLOAD_ERROR) from exc
    paths = sorted(directory.glob("*.mp4"))[:3]
    if status or not paths:
        raise HTTPException(422, DOWNLOAD_ERROR)
    return paths


@dataclass
class Clip:
    duration_ms: int
    cuts: list[int]
    pauses: list[int]
    strip: bytes


def parse_cuts(log: str, duration_ms: int) -> list[int]:
    times = {round(float(t) * 1000) for t in re.findall(r"showinfo[^\n]*?\bpts_time:\s*([\d.eE+-]+)", log)}
    return sorted(t for t in times if 0 < t < duration_ms)


def pauses_before_cuts(log: str, cuts: list[int]) -> list[int]:
    # Count the silent lead-in only, even if silence extends beyond the cut.
    pauses = []
    for start, end in re.findall(r"silence_start:\s*([\d.eE+-]+).*?silence_end:\s*([\d.eE+-]+)", log, re.S):
        left, right = round(float(start) * 1000), round(float(end) * 1000)
        for cut in cuts:
            if left < cut <= right + 80:
                pauses.append(min(right, cut) - left)
                break
    return pauses


def _strip(source: list[str], cuts: list[int], duration: int) -> bytes:
    # Up to four transitions spaced throughout each reference. Also sample
    # uncut clips, so the model can still see camera motion and punch-ins.
    selected = cuts if len(cuts) <= 4 else [cuts[round(i * (len(cuts) - 1) / 3)] for i in range(4)]
    times = sorted({max(0, min(duration - 100, cut + offset))
                    for cut in selected for offset in (-120, 120)})
    if not times:
        times = [int(duration * fraction) for fraction in (0, .3, .6, .9)]
    expr = "+".join(f"eq(selected_n,{i})*gte(t,{ms / 1000})" for i, ms in enumerate(times))
    filters = (
        f"setpts=PTS-STARTPTS,select='{expr}',scale=160:240:force_original_aspect_ratio=decrease,"
        "pad=160:240:(ow-iw)/2:(oh-ih)/2,setsar=1,tile=4x2"
    )
    result = subprocess.run(
        [*source, "-an", "-vf", filters, "-frames:v", "1", "-c:v", "mjpeg", "-f", "image2pipe", "-"],
        capture_output=True, check=True, timeout=20,
    )
    if not result.stdout:
        raise ValueError("No video frames")
    return result.stdout


def measure(path: Path) -> Clip:
    # Only accept local ISO media, never a network playlist disguised as a movie.
    local = ["-protocol_whitelist", "file", "-f", "mov", "-i", str(path)]
    try:
        probe = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
             "stream=duration:format=duration", "-of", "json", *local],
            capture_output=True, check=True, timeout=5,
        )
        metadata = json.loads(probe.stdout)
        seconds = metadata["streams"][0].get("duration") or metadata["format"]["duration"]
        duration = min(MAX_SECONDS * 1000, round(float(seconds) * 1000))
        if duration <= 0:
            raise ValueError("No video duration")
        source = ["ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-threads", "2",
                  "-t", str(MAX_SECONDS), *local]
        analysis = subprocess.run(
            [*source, "-map", "0:v:0", "-map", "0:a:0?",
             "-vf", "setpts=PTS-STARTPTS,scale='min(iw,480)':-2,select='gt(scene,0.28)',showinfo",
             "-af", "silencedetect=noise=-35dB:d=0.04", "-f", "null", "-"],
            capture_output=True, check=True, timeout=25,
        )
        log = analysis.stderr.decode(errors="replace")
        cuts = parse_cuts(log, duration)
        return Clip(duration, cuts, pauses_before_cuts(log, cuts), _strip(source, cuts, duration))
    except (ValueError, KeyError, IndexError, OverflowError, subprocess.SubprocessError) as exc:
        raise HTTPException(422, "Couldn’t read the video. Try another .mp4 or .mov from Photos.") from exc
