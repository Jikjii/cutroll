"""Turn one flat Gemini plan into a validated, fulfilled v2 edit."""

import asyncio
import logging
import os
import re

from google import genai
from google.genai import types
from pydantic import ValidationError

from api.dna.store import get_dna
from api.fulfillment.waterfall import fulfill
from api.templates.registry import get_template
from api.schemas import (
    BeatOverlay, BeatSource, CandidateClipInput, CarouselSlide, CreatorDNA, DirectRequest, DirectResponse,
    EDLBeat, EDLClause, GeminiBeatDecision, GeminiDirectorPlan, GeminiSlideDecision,
    OutputFormat, OverlayType, SfxCue, TemplateBlueprint, WordToken,
)

from . import optional_lookup
from .prompts import MAX_STRIPS, SYSTEM_PROMPT, build_parts

MAX_PAUSE_MS = 500


class DirectorError(Exception):
    """The upstream director failed or produced no usable edit."""


async def _personalize(req: DirectRequest) -> tuple[DirectRequest, TemplateBlueprint | None]:
    dna = req.creator_dna
    template, stored = await asyncio.gather(
        optional_lookup(get_template, req.template_id),
        optional_lookup(get_dna, dna.profile_id if dna else None),
    )
    try:
        template = TemplateBlueprint.model_validate(template) if template is not None else None
    except ValidationError:
        template = None
    if template and (template.format != req.output_format or template.template_id != req.template_id):
        template = None
    # The wire contract carries a profile id only within the supplied DNA.
    if stored and dna:
        try:
            newer = CreatorDNA.model_validate(stored)
        except ValidationError:
            return req, template
        if newer.profile_id == dna.profile_id and newer.version > dna.version:
            req = req.model_copy(update={"creator_dna": newer})
    return req, template


def _asset(
    req: DirectRequest, decision: GeminiBeatDecision | GeminiSlideDecision,
) -> tuple[BeatSource, CandidateClipInput | None]:
    source = decision.source
    if source == BeatSource.camera_roll:
        index = decision.candidate_index
        if index is not None and 0 <= index < min(MAX_STRIPS, len(req.candidates)):
            clip = req.candidates[index]
            if clip.local_identifier.strip() and clip.duration_ms > 0:
                return source, clip
        source = BeatSource.stock_video
    if source == BeatSource.talking_head and (
        req.mode != "talking_broll" or req.output_format == OutputFormat.carousel
    ):
        source = BeatSource.stock_video
    return source, None


def _overlay(decision: GeminiBeatDecision, duration: int) -> BeatOverlay | None:
    if decision.overlay_type == OverlayType.none:
        return None
    offset = min(decision.overlay_start_ms, duration - 1)
    return BeatOverlay(
        type=decision.overlay_type, text=decision.overlay_text, subtext=decision.overlay_subtext,
        position=decision.overlay_position, meme_id=decision.meme_id,
        start_offset_ms=offset, duration_ms=min(decision.overlay_duration_ms, duration - offset),
    )


def _dropped_words(words: list[WordToken], plan: GeminiDirectorPlan) -> set[int]:
    dropped = set()
    for start, end in zip(plan.dropped_word_start_indices, plan.dropped_word_end_indices):
        if end >= len(words):
            raise DirectorError("Dropped word index outside transcript")
        dropped.update(range(start, end + 1))

    # Backstop an explicit restart with a repeated opening even if the model
    # missed the deletion. Preserve unrelated speech before the abandoned take.
    tokens = [w.text.casefold().strip(".,!?-") for w in words]
    for i in range(1, len(tokens) - 2):
        if tokens[i:i + 2] != ["scratch", "that"]:
            continue
        cue = i - 1 if tokens[i - 1] == "actually" else i
        opening = tokens[i + 2:i + 4]
        start = next((j for j in reversed(range(cue)) if tokens[j:j + 2] == opening), cue)
        dropped.update(range(start, i + 2))
    return dropped


def _shots(words: list[WordToken], first: int, stop: int, left: int, right: int):
    """Balance long speech runs around 2.4s without cutting through words."""
    if right - left > 3800:
        while right - left > 3500:
            remaining = right - left
            target = left + remaining / max(2, round(remaining / 2400))
            cuts = (i for i in range(first + 1, stop) if left < words[i].startMs <= left + 3500)
            cut = min(cuts, key=lambda i: abs(words[i].startMs - target), default=None)
            if cut is None:
                # One unusually long ASR token. Keep its audio intact and
                # change the visual on the clock when no word boundary exists.
                boundary = round(target)
                yield first, first + 1, left, boundary
                left = boundary
            else:
                boundary = words[cut].startMs
                yield first, cut, left, boundary
                first, left = cut, boundary
    yield first, stop, left, right


def _kept_ranges(words: list[WordToken], decisions: list[GeminiBeatDecision], dropped: set[int]):
    # Also catch a stale overlay or prompt attached to a *different* beat.
    # Ignore shared vocabulary ("90% of") that survives in the final take.
    def terms(text):
        return set(re.findall(r"\w+", text.casefold()))

    removed, kept = set(), set()
    for i, word in enumerate(words):
        (removed if i in dropped else kept).update(terms(word.text))
    discarded = removed - kept
    word_index = cursor = 0
    for decision in sorted(decisions, key=lambda b: b.start_ms):
        start, end = max(cursor, decision.start_ms), decision.end_ms
        if end <= start:
            continue
        while word_index < len(words) and words[word_index].endMs <= start:
            word_index += 1
        stop = word_index
        while stop < len(words) and words[stop].startMs < end:
            stop += 1
        if stop == word_index:
            continue
        # A partially deleted decision's copy, visuals and decorations may
        # describe the abandoned take. Rebuild from surviving words only.
        trimmed = any(i in dropped for i in range(word_index, stop))
        clean = (decision.cleaned_text or "").split()
        stale_copy = not discarded.isdisjoint(terms(decision.cleaned_text or ""))
        decorations = " ".join(filter(None, (
            decision.overlay_text, decision.overlay_subtext, decision.visual_prompt,
            decision.fallback_query, decision.rationale, decision.meme_id,
        )))
        stale_art = not discarded.isdisjoint(terms(decorations))
        first = word_index
        elapsed = 0
        while first < stop:
            if first in dropped:
                first += 1
                continue
            limit = first + 1
            while (limit < stop and limit not in dropped
                   and words[limit].startMs - words[limit - 1].endMs <= MAX_PAUSE_MS):
                limit += 1
            left, right = max(start, words[first].startMs), min(end, words[limit - 1].endMs)
            for lo, hi, begin, finish in _shots(words, first, limit, left, right):
                if finish <= begin:
                    continue
                raw = " ".join(w.text for w in words[lo:hi])
                # Partition corrected copy once, including when ASR merged
                # or split words. Never repeat the entire line on each shot.
                scale = len(clean) / (stop - word_index)
                tokens = clean[round((lo - word_index) * scale):round((hi - word_index) * scale)]
                corrected = None if trimmed or stale_copy else " ".join(tokens) or None
                part = decision.model_copy(update={"cleaned_text": corrected})
                if trimmed or stale_art or stale_copy:
                    part.visual_prompt = part.fallback_query = corrected or raw
                    part.overlay_type = OverlayType.none
                    part.rationale = None
                    part.sfx = SfxCue.none
                elif elapsed and part.source in {BeatSource.ai_video, BeatSource.stock_video, BeatSource.meme_clip}:
                    # A split shot gets its own search instead of replaying the same asset.
                    part.visual_prompt = part.fallback_query = corrected or raw
                yield part, lo, hi, begin, finish, elapsed
                elapsed += finish - begin
                cursor = finish
            first = limit


def _replacement(decision: GeminiBeatDecision, text: str) -> tuple[BeatSource, str, str]:
    """Use the model's backup intent, never the rejected candidate's description."""
    route = decision.fallback_source
    query = " ".join(re.findall(r"[\w'-]+", text)[:10])
    if not query:
        return BeatSource.text_card, text, text
    if route == BeatSource.meme_clip or re.search(
        r"\b(bro|bruh|punchline|not doing that anymore|just kidding)\b", text, re.I
    ):
        return BeatSource.meme_clip, text, f"disbelief reaction {query}"
    if route == BeatSource.ai_video or re.search(
        r"\b(imagine|fantasy|medieval|blacksmith|dragon|futuristic|surreal|magical)\b", text, re.I
    ):
        return BeatSource.ai_video, f"Cinematic faceless POV, no text. {text}", query
    if route == BeatSource.text_card:
        return route, text, query
    return BeatSource.stock_video, text, query


def _cap_overlays(req: DirectRequest, beats: list[EDLBeat]) -> None:
    frequency = req.creator_dna.overlay_frequency if req.creator_dna else 0.35
    budget = max(1, round(len(beats) * min(frequency, 0.55)))
    # Prefer decorations on footage over extra callouts on text cards.
    for beat in sorted(beats, key=lambda b: b.source == BeatSource.text_card):
        if beat.overlay is not None:
            if budget:
                budget -= 1
            else:
                beat.overlay = None


def _video(req: DirectRequest, plan: GeminiDirectorPlan) -> tuple[list[EDLClause], list[EDLBeat]]:
    # GeminiDirectorPlan has no clauses field. Only the word spans selected by
    # beats survive. Never bridge omitted words when a clause id is reused.
    clauses: list[EDLClause] = []
    beats: list[EDLBeat] = []
    words = req.words
    dropped = _dropped_words(words, plan)
    used_local_ids: set[str] = set()
    used_ids = set()
    next_id = max((b.clause_id for b in plan.beats), default=0) + 1
    previous_id = None
    previous_word = -1
    cursor = 0
    for decision, word_index, stop, start, end, elapsed in _kept_ranges(words, plan.beats, dropped):
        source, clip = _asset(req, decision)
        if decision.source == BeatSource.camera_roll:
            if not clip or decision.visual_confidence < 0.65 or clip.local_identifier in used_local_ids:
                text = decision.cleaned_text or " ".join(w.text for w in words[word_index:stop])
                source, prompt, query = _replacement(decision, text)
                decision = decision.model_copy(update={"visual_prompt": prompt, "fallback_query": query})
                clip = None
            else:
                used_local_ids.add(clip.local_identifier)
        if (previous_id == decision.clause_id and word_index <= previous_word + 1
                and start - cursor <= MAX_PAUSE_MS):
            clause = clauses[-1]
            clause.endMs = end
            suffix = " ".join(w.text for w in words[previous_word + 1:stop])
            if suffix:
                clause.text += " " + suffix
        else:
            clause_id = decision.clause_id
            if clause_id in used_ids:
                clause_id, next_id = next_id, next_id + 1
            used_ids.add(clause_id)
            clause = EDLClause(
                id=clause_id, text=" ".join(w.text for w in words[word_index:stop]),
                startMs=start, endMs=end,
                priority=7 if clauses else 10, role="body" if clauses else "hook",
                isRetake=False, visualQuery=decision.fallback_query or decision.visual_prompt,
            )
            clauses.append(clause)
        previous_id, previous_word, cursor = decision.clause_id, stop - 1, end
        duration = end - start
        clip_start = min(decision.clip_start_ms + elapsed, max(0, clip.duration_ms - duration)) if clip else 0
        beats.append(EDLBeat(
            id=len(beats) + 1, clause_id=clause.id, start_ms=start, end_ms=end,
            source=source, cleaned_text=decision.cleaned_text,
            asset_local_identifier=clip.local_identifier if clip else None,
            clip_start_ms=clip_start, layout=decision.layout, motion=decision.motion,
            sfx=SfxCue.none if elapsed else decision.sfx, visual_prompt=decision.visual_prompt,
            fallback_query=decision.fallback_query, overlay=None if elapsed else _overlay(decision, duration),
            confidence=decision.confidence, rationale=decision.rationale,
        ))
    if not beats:
        raise DirectorError("Director returned no usable video beats")
    if len(clauses) > 1 and re.search(
        r"\b(follow|subscribe|comment|share|save|link in bio)\b", clauses[-1].text, re.I
    ):
        clauses[-1].role, clauses[-1].priority = "cta", 9
    return clauses, beats


def _carousel(req: DirectRequest, plan: GeminiDirectorPlan) -> list[CarouselSlide]:
    if len(plan.carousel_slides) < 5:
        raise DirectorError("Director returned fewer than five slides")
    slides = []
    for decision in sorted(plan.carousel_slides, key=lambda slide: slide.index)[:8]:
        source, clip = _asset(req, decision)
        slides.append(CarouselSlide(
            index=len(slides), headline=decision.headline, body=decision.body,
            source=source, asset_local_identifier=clip.local_identifier if clip else None,
            visual_prompt=decision.visual_prompt, overlay_style=decision.overlay_style,
            accent_color_hex=decision.accent_color_hex,
        ))
    return slides


def _limit_ai(req: DirectRequest, items: list[EDLBeat | CarouselSlide]) -> None:
    remaining = max(0, req.max_ai_clips) if req.allow_ai_generation else 0
    name = req.creator_dna.display_name.strip().casefold() if req.creator_dna else ""
    for item in items:
        if item.source != BeatSource.ai_video:
            continue
        prompt = item.visual_prompt.strip().casefold()
        # Keep explicit likeness requests away from the generator even if
        # the planner disregards the faceless-POV instruction.
        if not prompt or (name and re.search(rf"\b{re.escape(name)}\b", prompt)) or re.search(
            r"\b(creator|presenter|narrator|selfie|lookalike|talking head)\b", prompt
        ):
            item.source = BeatSource.text_card
        elif not remaining:
            item.source = BeatSource.stock_video
        else:
            remaining -= 1


async def direct(req: DirectRequest, client: genai.Client) -> DirectResponse:
    req, template = await _personalize(req)
    # The indices in Gemini's response refer to this exact ordered array.
    req = req.model_copy(update={"words": sorted(req.words, key=lambda w: w.startMs)})
    parts = build_parts(req, template)
    model = os.getenv("GEMINI_DIRECTOR_MODEL") or os.getenv("GEMINI_MODEL") or "gemini-3.5-flash-lite"
    try:
        response = await asyncio.wait_for(client.aio.models.generate_content(
            model=model, contents=parts,
            config=types.GenerateContentConfig(
                system_instruction=SYSTEM_PROMPT, response_mime_type="application/json",
                response_schema=GeminiDirectorPlan, temperature=0.25,
            ),
        ), timeout=60)
        plan = GeminiDirectorPlan.model_validate_json(response.text)
    except TimeoutError as exc:
        raise DirectorError("Director timed out") from exc
    except Exception as exc:
        logging.getLogger(__name__).warning("Director failed (%s)", type(exc).__name__)
        raise DirectorError("Director failed to produce a valid plan") from exc

    if req.output_format == OutputFormat.carousel:
        clauses, beats, slides = [], [], _carousel(req, plan)
    else:
        clauses, beats = _video(req, plan)
        slides = []
    _limit_ai(req, [*beats, *slides])
    _cap_overlays(req, beats)

    usage = getattr(response, "usage_metadata", None)
    input_tokens = getattr(usage, "prompt_token_count", None) or (
        len(SYSTEM_PROMPT) // 4 + sum(len(p.text) // 4 if p.text else 258 for p in parts)
    )
    output_tokens = getattr(usage, "candidates_token_count", None) or len(response.text) // 4
    output_tokens += getattr(usage, "thoughts_token_count", None) or 0
    dna = req.creator_dna
    summary = await fulfill(
        beats, slides, humor=dna.humor_style if dna else None,
        input_tokens=input_tokens, output_tokens=output_tokens,
    )
    # A failed reaction lookup may have added a fallback callout.
    _cap_overlays(req, beats)
    return DirectResponse(
        output_format=req.output_format, template_id=req.template_id,
        clauses=clauses, beats=beats, carousel_slides=slides,
        applied_dna_version=dna.version if dna else None, fulfillment_summary=summary,
    )
