"""Resolve Zeitgeist metadata to downloadable reactions via KLIPY."""

import os
from typing import NamedTuple

import httpx

from api.director import optional_lookup
from api.schemas import HumorStyle, ZeitgeistKind
from api.zeitgeist.index import search_zeitgeist

from . import attempt, media_url

TIMEOUT = 4.0


class Reaction(NamedTuple):
    url: str
    meme_id: str | None


class Seed(NamedTuple):
    query: str
    meme_id: str | None


async def _local(query: str, humor: HumorStyle | None, meme_id: str | None) -> Reaction | Seed | None:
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
        asset = item.get("asset_url") or ""
        if url := media_url(asset):
            return Reaction(url, item.get("item_id"))
        if asset.startswith("cutroll://seed/"):
            terms = [item["title"], *item.get("tags", [])[:3]]
            return Seed(" ".join(terms), item.get("item_id"))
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
            for fmt in ("mp4", "gif"):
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
    local = await attempt(_local(query, humor, meme_id), 1.1, provider="zeitgeist")
    if isinstance(local, Reaction):
        return local
    if isinstance(local, Seed):
        query = local.query
    category = "stickers" if sticker else "gifs"
    for name, search in (("KLIPY_API_KEY", _klipy), ("GIPHY_API_KEY", _giphy)):
        if search is _giphy and os.getenv("ALLOW_SERVER_GIPHY", "").lower() != "true":
            continue
        key = os.getenv(name)
        if key and query.strip():
            match = await attempt(search(client, key, category, query), TIMEOUT, provider=name.removesuffix("_API_KEY"))
            if match:
                return Reaction(match.url, local.meme_id) if local else match
    return None
