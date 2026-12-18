"""Multimodal edit planning for the v2 director."""

import asyncio
import inspect
import logging


async def optional_lookup(lookup, key, *, timeout=1.0):
    """Allow both local stores and async implementations of the optional hooks."""
    if lookup is None or not key:
        return None

    async def invoke():
        if inspect.iscoroutinefunction(lookup):
            return await lookup(key)
        result = await asyncio.to_thread(lookup, key)
        return await result if inspect.isawaitable(result) else result

    try:
        return await asyncio.wait_for(invoke(), timeout)
    except Exception as exc:
        logging.getLogger(__name__).warning("Optional lookup failed (%s)", type(exc).__name__)
        return None
