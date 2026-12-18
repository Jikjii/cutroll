"""Best-effort remote media providers for director plans."""

import asyncio
import logging
from urllib.parse import urlsplit


def media_url(value) -> str | None:
    if isinstance(value, str):
        url = urlsplit(value)
        if url.scheme in ("https", "http") and url.hostname:
            return value
    return None


async def attempt(operation, timeout: float):
    """Bound the entire operation, including polls. Never log provider keys or prompts."""
    try:
        return await asyncio.wait_for(operation, timeout)
    except Exception as exc:
        logging.getLogger(__name__).warning("Media lookup failed (%s)", type(exc).__name__)
        return None
