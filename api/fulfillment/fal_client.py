"""fal video generation, including queued responses under a single deadline."""

import asyncio
import os
from urllib.parse import urlsplit

import httpx

from . import media_url

TIMEOUT = 12.0
DEFAULT_MODEL = "minimax/h3-max-turbo/text-to-video"
ESTIMATED_DURATION_S = 3


def _video(data: dict) -> str | None:
    for result in (data, data.get("output"), data.get("response")):
        if isinstance(result, dict):
            video = result.get("video", result.get("video_url"))
            url = media_url(video.get("url") if isinstance(video, dict) else video)
            if url:
                return url
    return None


async def _generate(client: httpx.AsyncClient, key: str, prompt: str) -> str | None:
    model = os.getenv("FAL_VIDEO_MODEL", "").strip().strip("/") or DEFAULT_MODEL
    headers = {"Authorization": f"Key {key}"}
    payload: dict[str, str | int] = {
        "prompt": f"Faceless POV or scenery only. No faces or likenesses. {prompt}",
        "aspect_ratio": "9:16",
    }
    if model == DEFAULT_MODEL:
        # H3 defaults to five seconds. Match the duration budgeted by fulfillment.
        payload.update(duration=ESTIMATED_DURATION_S, resolution="768P", prompt_expansion_mode="disabled")
    response = await client.post(
        f"https://fal.run/{model}", headers=headers, timeout=TIMEOUT,
        json=payload,
    )
    response.raise_for_status()
    data = response.json()
    if url := _video(data):
        return url

    async def fetch(url: str) -> dict:
        # Never forward the provider key to an arbitrary response URL.
        parsed = urlsplit(url)
        if parsed.scheme != "https" or parsed.netloc not in {"queue.fal.run", "fal.run"}:
            raise ValueError("Invalid fal queue URL")
        result = await client.get(url, headers=headers, timeout=TIMEOUT)
        result.raise_for_status()
        return result.json()

    result_url = data.get("response_url")
    if not result_url and data.get("request_id"):
        app = "/".join(model.split("/")[:2])
        result_url = f"https://queue.fal.run/{app}/requests/{data['request_id']}"
    status_url = data.get("status_url") or (result_url and result_url + "/status")
    while status_url:
        if data.get("status") == "COMPLETED":
            return _video(await fetch(data.get("response_url") or result_url))
        if data.get("status") in {"FAILED", "CANCELLED", "CANCELED", "ERROR"} or data.get("error"):
            return None
        await asyncio.sleep(0.35)
        data = await fetch(status_url)
        if url := _video(data):
            return url
    return None


async def generate_video(client: httpx.AsyncClient, prompt: str) -> str | None:
    key = os.getenv("FAL_KEY", "").strip()
    if not key or not prompt.strip():
        return None
    return await asyncio.wait_for(_generate(client, key, prompt), TIMEOUT)
