"""Reaction search in the optional local index, then KLIPY and GIPHY."""

import os
from typing import NamedTuple

import httpx

from api.director import optional_lookup
from api.schemas import HumorStyle, ZeitgeistKind

from . import attempt, media_url

try:
    from api.zeitgeist.index import search_zeitgeist
except ImportError:
    search_zeitgeist = None

TIMEOUT = 4.0


class Reaction(NamedTuple):
    url: str
    meme_id: str | None


async def _local(query: str, humor: HumorStyle | None, meme_id: str | None) -> Reaction | None:
    items = await optional_lookup(search_zeitgeist, meme_id or query)
    if not items:
        return None
    for item in items if isinstance(items, (list, tuple)) else [items]:
        if not isinstance(item, dict):
            item = item.model_dump()
        if item.get("kind") not in (ZeitgeistKind.meme_clip, ZeitgeistKind.reaction_gif):
            continue
        if humor and item.get("humor_styles") and humor not in item["humor_styles"]:
            continue
        if url := media_url(item.get("asset_url")):
            return Reaction(url, item.get("item_id"))
    return None


async def _klipy(client, key, category, query):
    response = await client.get(
        f"https://api.klipy.com/api/v1/{key}/{category}/search",
        params={"q": query, "per_page": 5, "page": 1}, timeout=TIMEOUT,
    )
    response.raise_for_status()
    for item in response.json()["data"]["data"]:
        for size in ("md", "hd", "sm"):
            files = item.get("file", {}).get(size, {})
            for fmt in ("gif", "mp4"):
                if url := media_url(files.get(fmt, {}).get("url")):
                    return Reaction(url, str(item.get("id") or item.get("slug") or "") or None)
    return None


async def _giphy(client, key, category, query):
    response = await client.get(
        f"https://api.giphy.com/v1/{category}/search",
        params={"api_key": key, "q": query, "limit": 5, "rating": "pg-13"}, timeout=TIMEOUT,
    )
    response.raise_for_status()
    for item in response.json()["data"]:
        original = item.get("images", {}).get("original", {})
        if url := media_url(original.get("url")) or media_url(original.get("mp4")):
            return Reaction(url, item.get("id"))
    return None


async def search_reaction(
    client: httpx.AsyncClient, query: str, *, humor: HumorStyle | None = None,
    meme_id: str | None = None, sticker: bool = False,
) -> Reaction | None:
    if search_zeitgeist:
        match = await attempt(_local(query, humor, meme_id), 1.1)
        if match:
            return match
    category = "stickers" if sticker else "gifs"
    for name, search in (("KLIPY_API_KEY", _klipy), ("GIPHY_API_KEY", _giphy)):
        key = os.getenv(name)
        if key and query.strip():
            match = await attempt(search(client, key, category, query), TIMEOUT)
            if match:
                return match
    return None
