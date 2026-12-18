"""Resolve independent assets concurrently, then count final primary sources."""

import asyncio
from collections import Counter

import httpx

from api.schemas import (
    BeatOverlay, BeatSource, CarouselSlide, EDLBeat, FulfillmentSummary, HumorStyle, OverlayType,
)

from . import attempt, fal_client, meme_client, pexels_client


async def _primary(client: httpx.AsyncClient, item: EDLBeat | CarouselSlide, humor):
    query = (item.fallback_query if isinstance(item, EDLBeat) else None) or item.visual_prompt
    if item.source == BeatSource.ai_video:
        item.remote_asset_url = await attempt(
            fal_client.generate_video(client, item.visual_prompt), provider="fal", prompt=item.visual_prompt,
        )
        if item.remote_asset_url:
            return
        item.source = BeatSource.stock_video
    if item.source == BeatSource.stock_video:
        item.remote_asset_url = await attempt(
            pexels_client.search_video(client, query), pexels_client.TIMEOUT, provider="pexels",
        )
    elif item.source == BeatSource.meme_clip:
        reaction = await meme_client.search_reaction(client, query, humor=humor)
        item.remote_asset_url = reaction.url if reaction else None
    else:
        return
    if not item.remote_asset_url:
        item.source = BeatSource.text_card


async def _overlay(client: httpx.AsyncClient, beat: EDLBeat, overlay: BeatOverlay, humor):
    reaction = await meme_client.search_reaction(
        client, overlay.text or beat.fallback_query or beat.visual_prompt,
        humor=humor, meme_id=overlay.meme_id, sticker=overlay.type == OverlayType.sticker,
    )
    if reaction:
        overlay.asset_url, overlay.meme_id = reaction
    elif overlay.text:
        overlay.asset_url = None
        overlay.type = OverlayType.callout_card
        overlay.meme_id = None
    else:
        beat.overlay = None


async def fulfill(
    beats: list[EDLBeat], slides: list[CarouselSlide], *,
    humor: HumorStyle | None, input_tokens: int, output_tokens: int,
) -> FulfillmentSummary:
    items = [*beats, *slides]
    meme_beats = [beat for beat in beats if beat.source == BeatSource.meme_clip]
    async with httpx.AsyncClient() as client:
        await asyncio.gather(
            *(_primary(client, item, humor) for item in items
              if item.source in {BeatSource.ai_video, BeatSource.stock_video, BeatSource.meme_clip}),
            *(_overlay(client, beat, beat.overlay, humor) for beat in beats
              if beat.overlay and beat.overlay.type in {OverlayType.meme_popup, OverlayType.sticker}),
        )

    # callout_card is an overlay, not a BeatSource. Preserve any planned
    # decoration and add a text callout only after overlay lookups finish.
    for beat in meme_beats:
        if beat.source == BeatSource.text_card and beat.overlay is None:
            beat.overlay = BeatOverlay(
                type=OverlayType.callout_card, text=beat.fallback_query or beat.visual_prompt,
                duration_ms=beat.end_ms - beat.start_ms,
            )

    # Overlays decorate an existing shot and do not add a primary source.
    counts = Counter(item.source for item in items)
    # Flash-Lite estimate in USD per million tokens. Each successful fal request
    # generates a full clip even when the edit only uses part of it.
    gemini_cost = (0.30 * input_tokens + 2.50 * output_tokens) / 1_000_000
    ai_cost = 0.04 * fal_client.ESTIMATED_DURATION_S * counts[BeatSource.ai_video]
    return FulfillmentSummary(
        camera_roll_count=counts[BeatSource.camera_roll],
        ai_video_count=counts[BeatSource.ai_video],
        stock_count=counts[BeatSource.stock_video],
        meme_count=counts[BeatSource.meme_clip],
        card_count=counts[BeatSource.text_card],
        estimated_cost_usd=round(gemini_cost + ai_cost, 6),
    )
