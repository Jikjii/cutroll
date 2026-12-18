"""Turn one flat Gemini plan into a validated, fulfilled v2 edit."""

import asyncio
import json
import logging
import math
import os
import re

from google import genai
from google.genai import types
from pydantic import ValidationError

from api.dna.store import get_dna
from api.fulfillment.waterfall import fulfill
from api.templates.registry import get_template
from api.schemas import (
    BeatLayout, BeatOverlay, BeatSource, CandidateClipInput, CarouselSlide, CreatorDNA, DirectRequest, DirectResponse,
    EDLBeat, EDLClause, GeminiBeatDecision, GeminiDirectorPlan, GeminiSlideDecision,
    OutputFormat, OverlayType, SfxCue, TemplateBlueprint, WordToken,
)

from . import optional_lookup, prosody
from .prompts import MAX_STRIPS, SYSTEM_PROMPT, build_parts

logger = logging.getLogger(__name__)


class DirectorError(Exception):
    """The upstream director failed or produced no usable edit."""


def validation_errors(exc: ValidationError) -> list[dict]:
    """Keep field locations, types and messages without logging model inputs."""
    return exc.errors(include_input=False, include_context=False, include_url=False)


async def _personalize(req: DirectRequest) -> tuple[DirectRequest, TemplateBlueprint | None]:
    dna = req.creator_dna
    template, stored = await asyncio.gather(
        optional_lookup(get_template, req.template_id),
        optional_lookup(get_dna, dna.profile_id if dna else None),
    )
    try:
        template = TemplateBlueprint.model_validate(template) if template is not None else None
    except ValidationError as exc:
        logger.warning("Ignoring invalid director template: %s", validation_errors(exc))
        template = None
    if template and (template.format != req.output_format or template.template_id != req.template_id):
        template = None
    # The wire contract carries a profile id only within the supplied DNA.
    if stored and dna:
        try:
            newer = CreatorDNA.model_validate(stored)
        except ValidationError as exc:
            logger.warning("Ignoring invalid stored DNA: %s", validation_errors(exc))
            return req, template
        if newer.profile_id == dna.profile_id and newer.version > dna.version:
            # A server profile must never grant permissions absent on this request.
            newer = newer.model_copy(update={
                "allow_ai_video": dna.allow_ai_video, "allow_text_cards": dna.allow_text_cards,
            })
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
    if decision.overlay_type == OverlayType.none or decision.overlay_position != "top":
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


def _shots(words, first, stop, left, right, dna, interrupts):
    """Break on emphasis words and balance remaining speech around preset cadence."""
    while first < stop:
        hook = left - words[0].startMs < 3000
        target = round(1000 * (dna.hook_cut_cadence_sec if hook else dna.target_cut_cadence_sec))
        maximum = round(target * 1.45)
        cuts = [i for i in range(first + 1, stop) if left < words[i].startMs <= left + maximum]
        cut = next((i for i in cuts if words[i].startMs in interrupts), None)
        if cut is None:
            if right - left <= maximum:
                break
            ideal = left + (target if hook else (right - left) / max(2, round((right - left) / target)))
            cut = min(cuts, key=lambda i: abs(words[i].startMs - ideal), default=None)
            if cut is None:
                boundary = round(ideal)
                yield first, first + 1, left, boundary
                left = boundary
                continue
        boundary = words[cut].startMs
        yield first, cut, left, boundary
        first, left = cut, boundary
    yield first, stop, left, right


def _kept_ranges(words: list[WordToken], decisions: list[GeminiBeatDecision], dropped: set[int],
                 dna: CreatorDNA, interrupts: set[int]):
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
                   and words[limit].startMs - words[limit - 1].endMs <= dna.max_pause_ms):
                limit += 1
            left, right = max(start, words[first].startMs), min(end, words[limit - 1].endMs)
            for lo, hi, begin, finish in _shots(words, first, limit, left, right, dna, interrupts):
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
        return BeatSource.backdrop, text, text
    if route == BeatSource.meme_clip or re.search(
        r"\b(bro|bruh|punchline|not doing that anymore|just kidding)\b", text, re.I
    ):
        return BeatSource.meme_clip, text, f"disbelief reaction {query}"
    if route == BeatSource.ai_video or re.search(
        r"\b(imagine|fantasy|medieval|blacksmith|dragon|futuristic|surreal|magical)\b", text, re.I
    ):
        return BeatSource.ai_video, f"Cinematic faceless POV, no text. {text}", query
    return BeatSource.stock_video, text, query


def _cap_overlays(req: DirectRequest, beats: list[EDLBeat]) -> None:
    frequency = req.creator_dna.overlay_frequency if req.creator_dna else 0.35
    budget = max(1, round(len(beats) * min(frequency, 0.55)))
    for beat in beats:
        if beat.overlay is not None:
            if budget:
                budget -= 1
            else:
                beat.overlay = None


def _video(req: DirectRequest, plan: GeminiDirectorPlan, cues: prosody.Cues) -> tuple[list[EDLClause], list[EDLBeat]]:
    # GeminiDirectorPlan has no clauses field. Only the word spans selected by
    # beats survive. Never bridge omitted words when a clause id is reused.
    clauses: list[EDLClause] = []
    beats: list[EDLBeat] = []
    words = req.words
    dropped = _dropped_words(words, plan)
    dna = req.creator_dna or CreatorDNA()
    interrupts = set(cues.peak_words)
    for start, end in cues.dead_zones:
        candidates = [w.startMs for i, w in enumerate(words) if start <= w.startMs < end and i not in dropped]
        if candidates:
            interrupts.add(min(candidates, key=lambda t: abs(t - (start + end) / 2)))
    used_local_ids: set[str] = set()
    used_ids = set()
    next_id = max((b.clause_id for b in plan.beats), default=0) + 1
    previous_id = None
    previous_word = -1
    cursor = 0
    for decision, word_index, stop, start, end, elapsed in _kept_ranges(words, plan.beats, dropped, dna, interrupts):
        source, clip = _asset(req, decision)
        if decision.source == BeatSource.camera_roll:
            if not clip or decision.visual_confidence < dna.broll_confidence_threshold or clip.local_identifier in used_local_ids:
                text = decision.cleaned_text or " ".join(w.text for w in words[word_index:stop])
                if req.talking_head:
                    source, prompt, query = BeatSource.talking_head, text, text
                else:
                    source, prompt, query = _replacement(decision, text)
                decision = decision.model_copy(update={"visual_prompt": prompt, "fallback_query": query})
                clip = None
            else:
                used_local_ids.add(clip.local_identifier)
        if req.talking_head and (
            source in {BeatSource.stock_video, BeatSource.backdrop}
            or (source == BeatSource.meme_clip and (not dna.meme_density or decision.visual_confidence < 0.7))
        ):
            source = BeatSource.talking_head
        if (previous_id == decision.clause_id and word_index <= previous_word + 1
                and start - cursor <= dna.max_pause_ms):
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
    if req.talking_head:
        memes = [b for b in beats if b.source == BeatSource.meme_clip]
        budget = math.ceil(len(beats) * dna.meme_density)
        for beat in sorted(memes, key=lambda b: -b.confidence)[budget:]:
            beat.source = BeatSource.talking_head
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
    remaining = max(0, req.max_ai_clips) if req.ai_enabled else 0
    fallback = BeatSource.talking_head if req.talking_head else BeatSource.stock_video
    name = req.creator_dna.display_name.strip().casefold() if req.creator_dna else ""
    for item in items:
        if item.source == BeatSource.text_card and not (req.creator_dna and req.creator_dna.allow_text_cards):
            item.source = fallback
        if item.source != BeatSource.ai_video:
            continue
        prompt = item.visual_prompt.strip().casefold()
        # Keep explicit likeness requests away from the generator even if
        # the planner disregards the faceless-POV instruction.
        if not prompt or (name and re.search(rf"\b{re.escape(name)}\b", prompt)) or re.search(
            r"\b(creator|presenter|narrator|selfie|lookalike|talking head)\b", prompt
        ):
            item.source = fallback
        elif not remaining:
            item.source = fallback
        else:
            remaining -= 1


def _number(value) -> float | None:
    """Leave unparseable values for Pydantic to diagnose at their original field."""
    try:
        number = float(value)
    except (TypeError, ValueError, OverflowError):
        return None
    return number if math.isfinite(number) else None


def _normalize_asset(item: dict) -> None:
    for key in ("source", "fallback_source"):
        if key not in item:
            continue
        value = item[key]
        normalized = value.strip().lower() if isinstance(value, str) else ""
        try:
            item[key] = BeatSource(normalized)
        except ValueError:
            item[key] = BeatSource.talking_head
    # A negative sentinel means no match. Never redirect it to candidate zero.
    index = _number(item.get("candidate_index"))
    if index is not None and index < 0:
        item["candidate_index"] = None


def _empty_beat(beat) -> bool:
    if not isinstance(beat, dict):
        return beat is None or (isinstance(beat, str) and not beat.strip())
    # Null or omitted cleaned_text is supported for transcript-based edits.
    text = beat.get("cleaned_text")
    if text is None:
        text = beat.get("visual_prompt")
    return not beat or (isinstance(text, str) and not text.strip())


def _normalize_beat(beat: dict, words: list[WordToken]) -> None:
    _normalize_asset(beat)
    for key in ("layout", "motion", "sfx", "overlay_type", "overlay_position"):
        if isinstance(beat.get(key), str):
            beat[key] = beat[key].strip().lower()
    for key in ("visual_confidence", "confidence"):
        if (value := _number(beat.get(key))) is not None:
            beat[key] = min(1.0, max(0.0, value))
    for key in ("start_ms", "end_ms", "clip_start_ms", "overlay_start_ms", "overlay_duration_ms"):
        if (value := _number(beat.get(key))) is not None:
            beat[key] = max(1 if key == "overlay_duration_ms" else 0, round(value))

    start, end = beat.get("start_ms"), beat.get("end_ms")
    if isinstance(start, int) and isinstance(end, int):
        if end < start:
            beat["start_ms"], beat["end_ms"] = end, start
        elif end == start:
            # Preserve a whole spoken word when the model repeats its start time.
            beat["end_ms"] = next((w.endMs for w in words if w.startMs <= start < w.endMs), start + 1)


def _parse_plan(text: str, words: list[WordToken]) -> GeminiDirectorPlan:
    data = json.loads(text)
    if not isinstance(data, dict):
        return GeminiDirectorPlan.model_validate(data)

    if isinstance(data.get("beats"), list):
        data["beats"] = [b for b in data["beats"] if not _empty_beat(b)]
        for beat in data["beats"]:
            if isinstance(beat, dict):
                _normalize_beat(beat, words)
    if isinstance(data.get("carousel_slides"), list):
        for slide in data["carousel_slides"]:
            if isinstance(slide, dict):
                _normalize_asset(slide)
                if (index := _number(slide.get("index"))) is not None:
                    slide["index"] = max(0, round(index))
    return GeminiDirectorPlan.model_validate(data)


async def _generate_plan(
    client: genai.Client, parts: list[types.Part], words: list[WordToken],
) -> tuple[GeminiDirectorPlan, int, int]:
    model = os.getenv("GEMINI_DIRECTOR_MODEL") or os.getenv("GEMINI_MODEL") or "gemini-3.5-flash-lite"
    instruction = SYSTEM_PROMPT
    input_tokens = output_tokens = 0
    for attempt, temperature in enumerate((0.25, 0.0), start=1):
        try:
            response = await asyncio.wait_for(client.aio.models.generate_content(
                model=model, contents=parts,
                config=types.GenerateContentConfig(
                    system_instruction=instruction, response_mime_type="application/json",
                    response_schema=GeminiDirectorPlan, temperature=temperature,
                ),
            ), timeout=60)
            text = response.text or ""
            # Include billed tokens from a rejected first response as well.
            usage = getattr(response, "usage_metadata", None)
            input_tokens += getattr(usage, "prompt_token_count", None) or (
                len(instruction) // 4 + sum(len(p.text) // 4 if p.text else 258 for p in parts)
            )
            output_tokens += getattr(usage, "candidates_token_count", None) or len(text) // 4
            output_tokens += getattr(usage, "thoughts_token_count", None) or 0
            return _parse_plan(text, words), input_tokens, output_tokens
        except (ValidationError, json.JSONDecodeError) as exc:
            errors = validation_errors(exc) if isinstance(exc, ValidationError) else str(exc)
            logger.warning("Invalid director plan (attempt %d): %s", attempt, errors)
            if attempt == 2:
                raise DirectorError("Director failed to produce a valid plan") from exc
            instruction = f"{SYSTEM_PROMPT}\nReturn corrected JSON. Previous validation errors: {str(errors)[:500]}"
        except TimeoutError as exc:
            raise DirectorError("Director timed out") from exc
        except Exception as exc:
            logger.warning("Director failed (%s)", type(exc).__name__)
            raise DirectorError("Director failed to produce a valid plan") from exc


async def direct(req: DirectRequest, client: genai.Client) -> DirectResponse:
    req, template = await _personalize(req)
    # The indices in Gemini's response refer to this exact ordered array.
    req = req.model_copy(update={"words": sorted(req.words, key=lambda w: w.startMs)})
    style = req.creator_dna or CreatorDNA()
    cues = prosody.detect(req.retention_signals if req.talking_head else None, req.words, style)
    parts = build_parts(req, template, cues)
    plan, input_tokens, output_tokens = await _generate_plan(client, parts, req.words)

    if req.output_format == OutputFormat.carousel:
        clauses, beats, slides = [], [], _carousel(req, plan)
    else:
        clauses, beats = _video(req, plan, cues)
        slides = []
    _limit_ai(req, [*beats, *slides])
    if req.talking_head:
        for beat in beats:
            beat.overlay = None
            beat.layout = BeatLayout.fullscreen
    _cap_overlays(req, beats)

    dna = req.creator_dna
    summary = await fulfill(
        beats, slides, humor=dna.humor_style if dna else None,
        input_tokens=input_tokens, output_tokens=output_tokens,
        talking_head=req.talking_head, creator_dna=dna,
    )
    report, fade = None, 0
    if beats:
        report, fade = prosody.finish(beats, clauses, req.words, cues, style)
    return DirectResponse(
        output_format=req.output_format, template_id=req.template_id,
        clauses=clauses, beats=beats, carousel_slides=slides,
        retention_report=report, loop_crossfade_ms=fade,
        eye_anchor=req.retention_signals.eye_anchor if req.talking_head and req.retention_signals else None,
        applied_dna_version=dna.version if dna else None, fulfillment_summary=summary,
    )
