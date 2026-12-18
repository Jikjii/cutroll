"""Best-effort remote media providers for director plans."""

import asyncio
import logging
import os
from urllib.parse import urlsplit

import httpx


def media_url(value) -> str | None:
    if isinstance(value, str):
        url = urlsplit(value)
        if url.scheme == "https" and url.hostname:
            return value
    return None


async def attempt(operation, timeout: float | None = None, *, provider: str, prompt: str = ""):
    """Report provider failures and allow the next fallback."""
    try:
        return await asyncio.wait_for(operation, timeout)
    except httpx.HTTPStatusError as exc:
        # Search URLs contain user queries and sometimes API keys. KLIPY
        # additionally puts its key in the path. Providers may echo either.
        request_url = exc.request.url
        url = str(request_url.copy_with(query=None))
        body = exc.response.text
        for value in (prompt, request_url.params.get("query"), request_url.params.get("q")):
            if value:
                body = body.replace(value, "[redacted]")
        for name in ("FAL_KEY", "PEXELS_API_KEY", "KLIPY_API_KEY", "GIPHY_API_KEY"):
            if key := os.getenv(name, "").strip():
                url = url.replace(key, "[redacted]")
                body = body.replace(key, "[redacted]")
        logging.getLogger(__name__).warning(
            "%s lookup failed HTTP %s url=%s body=%r", provider, exc.response.status_code, url, body[:300],
        )
    except Exception as exc:
        logging.getLogger(__name__).warning("%s lookup failed (%s)", provider, type(exc).__name__)
    return None
