"""Portrait MP4 search for stock footage."""

import os

import httpx

from . import attempt, media_url

TIMEOUT = 5.0


async def _search(client: httpx.AsyncClient, key: str, query: str) -> str | None:
    response = await client.get(
        "https://api.pexels.com/v1/videos/search",
        headers={"Authorization": key},
        params={"query": query, "orientation": "portrait", "per_page": 10},
        timeout=TIMEOUT,
    )
    response.raise_for_status()
    best, best_rank = None, None
    for video in response.json().get("videos", []):
        for file in video.get("video_files", []):
            width, height = file.get("width") or 0, file.get("height") or 0
            link = media_url(file.get("link"))
            if not link or file.get("file_type") != "video/mp4" or not 0 < width < height:
                continue
            # Prefer HD near 9:16, avoiding unnecessary 4K downloads on mobile.
            rank = (width >= 720, -abs(width / height - 9 / 16), -abs(width - 1080))
            if best_rank is None or rank > best_rank:
                best, best_rank = link, rank
    return best


async def search_video(client: httpx.AsyncClient, query: str) -> str | None:
    key = os.getenv("PEXELS_API_KEY")
    if not key or not query.strip():
        return None
    return await attempt(_search(client, key, query), TIMEOUT)
