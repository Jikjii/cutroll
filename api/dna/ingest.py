"""Fetch short public references from a configured scraper, then yt-dlp."""

import json
import logging
import os
import re
import signal
import subprocess
import sys
from dataclasses import dataclass, field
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


SCAN_LIMIT = 15


@dataclass
class Profile:
    name: str | None = None
    avatar_url: str | None = None
    videos: list[dict] = field(default_factory=list)

    def merge(self, other: "Profile") -> None:
        self.name = self.name or other.name
        self.avatar_url = self.avatar_url or other.avatar_url
        if len(other.videos) >= len(self.videos):
            self.videos = other.videos


def _image(*values) -> str | None:
    for value in values:
        if isinstance(value, dict):
            value = value.get("url_list") or value.get("urlList") or value.get("url")
        if isinstance(value, list):
            value = next(iter(value), None)
        if isinstance(value, str) and value.startswith("https://"):
            return value
    return None


def _profile(posts: list[dict]) -> Profile:
    profile = Profile()
    for post in posts[:SCAN_LIMIT]:
        author = post.get("authorMeta") or post.get("author") or {}
        if not isinstance(author, dict):
            author = {}
        handle = author.get("unique_id") or author.get("uniqueId") or author.get("name") or post.get("uploader")
        if isinstance(handle, str) and re.fullmatch(HANDLE, "@" + handle.lstrip("@")):
            profile.name = "@" + handle.lstrip("@")
        profile.avatar_url = profile.avatar_url or _image(
            author.get("avatar_larger"), author.get("avatar_medium"), author.get("avatar_thumb"),
            author.get("avatar"), author.get("avatarLarger"), author.get("avatarThumb"),
            post.get("uploader_avatar"), post.get("uploader_avatar_url"), post.get("channel_thumbnail"),
            post.get("uploader_thumbnail"), post.get("avatar_url"),
        )
        video = post.get("videoMeta") or post.get("video") or {}
        stats = post.get("statistics") or post.get("stats") or {}
        caption = post.get("desc") or post.get("text") or post.get("description") or post.get("title") or ""
        views = stats.get("play_count") or stats.get("playCount") or post.get("playCount") or post.get("view_count")
        profile.videos.append({
            "caption": str(caption)[:400],
            "views": int(views) if str(views).isdecimal() else 0,
            "thumbnail_url": _image(video.get("cover"), video.get("coverUrl"), video.get("origin_cover"),
                                    (post.get("covers") or {}).get("default"), post.get("thumbnail"),
                                    post.get("coverUrl")),
        })
    return profile


async def _ensembledata(client: httpx.AsyncClient, source: Source, token: str,
                        metadata_only: bool = False) -> list[dict]:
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
        posts = posts.get("data", [posts])
    return posts[:SCAN_LIMIT]


async def _apify(client: httpx.AsyncClient, source: Source, token: str,
                 metadata_only: bool = False) -> list[dict]:
    target = {"profiles": [source.profile]} if source.profile else {"postURLs": [source.url]}
    response = await client.post(
        "https://api.apify.com/v2/acts/therealdude~tiktok-scraper/run-sync-get-dataset-items",
        headers={"Authorization": f"Bearer {token}"}, params={"timeout": 25},
        json={**target, "resultsPerPage": SCAN_LIMIT if metadata_only else 3,
              "shouldDownloadVideos": not metadata_only, "downloadWithoutWatermark": not metadata_only},
    )
    response.raise_for_status()
    return response.json()[:SCAN_LIMIT]


def _references(posts: list[dict]) -> list[str]:
    urls = []
    for post in posts:
        video = post.get("video") or {}
        streams = (video.get("play_addr") or {}).get("url_list")
        url = post.get("downloadUrl") or (streams[0] if streams else None)
        duration = post.get("duration") or (post.get("videoMeta") or {}).get("duration")
        if streams:
            duration = float(video.get("duration") or 0) / 1000
        if url and 0 < float(duration or 0) < MAX_SECONDS:
            urls.append(url)
    return urls[:3]


async def _scan(client, provider, handle, token, profile):
    # A missing profile page must never discard a playable single-post reference.
    try:
        with anyio.move_on_after(12):
            recent = _profile(await provider(client, tiktok_source(handle), token, metadata_only=True))
            profile.merge(recent)
    except (httpx.HTTPError, ValueError, TypeError, KeyError, AttributeError):
        logger.info("DNA metadata scan unavailable")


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


def _yt_profile(directory: Path, source: Source) -> Profile:
    # Reuse the reference extraction for identity, then list the profile without
    # resolving or downloading any additional media streams.
    profile = Profile()
    try:
        posts = [json.loads(path.read_text(encoding="utf-8"))
                 for path in sorted(directory.glob("[0-9]*.info.json"))[:3]]
        profile = _profile(posts)
        handle = source.name or profile.name
        if handle:
            listing = subprocess.run([
                sys.executable, "-m", "yt_dlp", "--ignore-config", "--no-cache-dir", "--quiet",
                "--socket-timeout", "5", "--retries", "0", "--flat-playlist", "--skip-download",
                "--playlist-end", str(SCAN_LIMIT), "--dump-json", "--", tiktok_source(handle).url,
            ], cwd=directory, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10)
            recent = _profile([json.loads(line) for line in listing.stdout.splitlines()[:SCAN_LIMIT]])
            profile.merge(recent)
    except (OSError, subprocess.SubprocessError, ValueError, TypeError, AttributeError):
        logger.info("yt-dlp profile metadata unavailable")
    return profile


def _yt_dlp(url: str, directory: Path) -> list[Path]:
    args = [
        sys.executable, "-m", "yt_dlp", "--ignore-config", "--no-cache-dir", "--quiet",
        "--socket-timeout", "6", "--retries", "0", "--extractor-retries", "0",
        "--match-filter", f"duration < {MAX_SECONDS}", "--max-filesize", "100M",
        "--write-info-json", "--playlist-end", "3", "--lazy-playlist", "--download-sections", f"*0-{MAX_SECONDS}",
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


async def fetch(source: Source, directory: Path) -> tuple[list[media.Clip], str, Profile]:
    metadata = Profile()
    providers = (("ensembledata", "ENSEMBLEDATA_API_TOKEN", _ensembledata),
                 ("apify", "APIFY_API_TOKEN", _apify))
    for name, variable, provider in providers:
        token = os.getenv(variable, "").strip()
        if not token:
            continue
        paths = []
        profile = Profile()
        try:
            # Bound the entire HTTP phase, including slow trickles and all three downloads.
            with anyio.fail_after(40):
                async with httpx.AsyncClient(timeout=httpx.Timeout(28, connect=4)) as client:
                    posts = await provider(client, source, token)
                    profile = _profile(posts)
                    handle = source.name or profile.name
                    urls = _references(posts)
                    async with anyio.create_task_group() as group:
                        # EnsembleData profile posts already contain the complete scan.
                        if handle and (not source.profile or provider is _apify):
                            group.start_soon(_scan, client, provider, handle, token, profile)
                        for index, url in enumerate(urls):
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
        metadata.merge(profile)
        clips = await _measure(paths)
        if clips:
            return clips, name, metadata

    try:
        paths = await run_in_threadpool(_yt_dlp, source.url, directory)
    except OSError as exc:
        raise HTTPException(422, DOWNLOAD_ERROR) from exc
    clips = await _measure(paths)
    if not clips:
        raise HTTPException(422, DOWNLOAD_ERROR)
    metadata.merge(await run_in_threadpool(_yt_profile, directory, source))
    return clips, "yt_dlp", metadata
