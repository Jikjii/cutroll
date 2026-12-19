"""Fetch short public references from a configured scraper, then yt-dlp."""

import logging
import os
import re
import signal
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

import anyio
import httpx
from fastapi import HTTPException
from starlette.concurrency import run_in_threadpool

from . import media
from .media import MAX_SECONDS

logger = logging.getLogger(__name__)
MAX_BYTES = 100 * 1024 * 1024
DOWNLOAD_ERROR = (
    "TikTok blocked the request or the videos are unavailable. "
    "Save a TikTok as an .mp4 and upload it from Photos."
)
HANDLE = r"@[a-zA-Z0-9_.]{1,24}"


@dataclass(frozen=True)
class Source:
    url: str
    name: str | None

    @property
    def profile(self) -> str | None:
        if self.name and "/video/" not in self.url:
            return self.name[1:]
        return None

    @property
    def cache_key(self) -> str:
        return self.profile or self.url


def tiktok_source(value: str) -> Source:
    value = value.strip()
    if re.fullmatch(HANDLE, value):
        value = "https://www.tiktok.com/" + value
    url = re.split(r"[?#]", value)[0].rstrip("/")
    match = re.fullmatch(
        rf"https://(?:www\.|m\.)?tiktok\.com/({HANDLE})(/video/[0-9]+)?", url, re.I | re.ASCII
    )
    if match:
        name = match[1].lower()
        return Source("https://www.tiktok.com/" + name + (match[2] or "").lower(), name)
    # Share codes are case sensitive and must not be resolved on a cache hit.
    match = re.fullmatch(r"https://((?:vm|vt)\.tiktok\.com/|www\.tiktok\.com/t/)(\w+)", url, re.I | re.ASCII)
    if match:
        return Source(f"https://{match[1].lower()}{match[2]}/", None)
    raise HTTPException(422, "Paste a TikTok @handle or a TikTok video link.")


async def _ensembledata(client: httpx.AsyncClient, source: Source, token: str) -> list[str]:
    if source.profile:
        endpoint = "user/posts"
        params = {"username": source.profile, "depth": 1}
    else:
        endpoint = "post/info"
        params = {"url": source.url}
    response = await client.get(f"https://ensembledata.com/apis/tt/{endpoint}",
                                params={**params, "token": token})
    response.raise_for_status()
    posts = response.json()["data"]
    if isinstance(posts, dict):
        posts = posts["data"]
    urls = []
    for post in posts:
        video = post.get("video") or {}
        # play_addr is the original stream. download_addr can have a watermark.
        streams = (video.get("play_addr") or {}).get("url_list")
        if streams and 0 < float(video.get("duration") or 0) < MAX_SECONDS * 1000:
            urls.append(streams[0])
    return urls


async def _apify(client: httpx.AsyncClient, source: Source, token: str) -> list[str]:
    target = {"profiles": [source.profile]} if source.profile else {"postURLs": [source.url]}
    response = await client.post(
        "https://api.apify.com/v2/acts/therealdude~tiktok-scraper/run-sync-get-dataset-items",
        headers={"Authorization": f"Bearer {token}"}, params={"timeout": 25},
        json={**target, "resultsPerPage": 3, "shouldDownloadVideos": True,
              "downloadWithoutWatermark": True},
    )
    response.raise_for_status()
    return [post["downloadUrl"] for post in response.json()
            if post.get("downloadUrl") and 0 < float(post.get("duration") or 0) < MAX_SECONDS]


async def _download(client: httpx.AsyncClient, url: str, path: Path) -> None:
    # Only fetch direct media on known CDN/storage hosts. Never follow arbitrary redirects.
    target = httpx.URL(url)
    if (target.scheme != "https" or target.port or target.userinfo or
            not target.host.endswith((".tiktokcdn.com", ".tiktokcdn-us.com", ".tiktokv.com",
                                      ".tiktokcdn-eu.com", ".apify.com", ".apifyusercontent.com"))):
        raise ValueError("Unexpected media host")
    async with client.stream("GET", target, timeout=8) as response:
        response.raise_for_status()
        if int(response.headers.get("content-length", 0)) > MAX_BYTES:
            raise ValueError("Oversized video")
        size = 0
        async with await anyio.open_file(path, "wb") as output:
            async for chunk in response.aiter_bytes(128 * 1024):
                size += len(chunk)
                if size > MAX_BYTES:
                    raise ValueError("Oversized video")
                await output.write(chunk)
            if not size:
                raise ValueError("Empty video")


def _yt_dlp(url: str, directory: Path) -> list[Path]:
    args = [
        sys.executable, "-m", "yt_dlp", "--ignore-config", "--no-cache-dir", "--quiet",
        "--socket-timeout", "6", "--retries", "0", "--extractor-retries", "0",
        "--match-filter", f"duration < {MAX_SECONDS}", "--max-filesize", "100M",
        "--playlist-end", "3", "--lazy-playlist", "--download-sections", f"*0-{MAX_SECONDS}",
        "--format", "best[ext=mp4][height<=480]/worst[ext=mp4]",
        "--output", "%(autonumber)s.%(ext)s", "--", url,
    ]
    # yt-dlp spawns ffmpeg to fetch a time range. Kill the process group on Render.
    with subprocess.Popen(args, cwd=directory, start_new_session=os.name == "posix",
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as process:
        try:
            process.wait(timeout=30)
        except subprocess.TimeoutExpired as exc:
            if os.name == "posix":
                os.killpg(process.pid, signal.SIGKILL)
            else:
                process.kill()
            raise HTTPException(422, DOWNLOAD_ERROR) from exc
    paths = sorted(directory.glob("[0-9]*.mp4"))[:3]
    if not paths:
        raise HTTPException(422, DOWNLOAD_ERROR)
    return paths


async def _measure(paths: list[Path]) -> list[media.Clip]:
    clips = []
    for path in paths:
        try:
            clips.append(await run_in_threadpool(media.measure, path))
        except HTTPException as exc:
            if exc.status_code != 422:
                raise
            # A blocked CDN may return HTML with a 200. Keep other playable references.
    return clips


async def fetch(source: Source, directory: Path) -> tuple[list[media.Clip], str]:
    providers = (("ensembledata", "ENSEMBLEDATA_API_TOKEN", _ensembledata),
                 ("apify", "APIFY_API_TOKEN", _apify))
    for name, variable, provider in providers:
        token = os.getenv(variable, "").strip()
        if not token:
            continue
        paths = []
        try:
            # Bound the entire HTTP phase, including slow trickles and all three downloads.
            with anyio.fail_after(40):
                async with httpx.AsyncClient(timeout=httpx.Timeout(28, connect=4)) as client:
                    urls = await provider(client, source, token)
                    for index, url in enumerate(urls[:3]):
                        path = directory / f"{name}-{index}.mp4"
                        try:
                            await _download(client, url, path)
                            paths.append(path)
                        except (httpx.HTTPError, httpx.InvalidURL, TypeError, ValueError) as exc:
                            logger.warning("DNA download failed provider=%s error=%s", name, type(exc).__name__)
        except (httpx.HTTPError, httpx.InvalidURL, TimeoutError, ValueError, TypeError,
                KeyError, AttributeError) as exc:
            # Provider errors can contain tokens and signed URLs. Log only the type.
            logger.warning("DNA ingest failed provider=%s error=%s", name, type(exc).__name__)
        clips = await _measure(paths)
        if clips:
            return clips, name

    try:
        paths = await run_in_threadpool(_yt_dlp, source.url, directory)
    except OSError as exc:
        raise HTTPException(422, DOWNLOAD_ERROR) from exc
    clips = await _measure(paths)
    if not clips:
        raise HTTPException(422, DOWNLOAD_ERROR)
    return clips, "yt_dlp"
