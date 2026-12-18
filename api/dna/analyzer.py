import json
import math
import os
import re

from fastapi import HTTPException
from google import genai
from google.genai import types
from pydantic import Base64Encoder

from .store import list_starter_presets, upsert_dna

if "." in __package__:
    from ..schemas import AnalyzeProfileRequest, CreatorDNA, GeminiDNADraft
else:
    from schemas import AnalyzeProfileRequest, CreatorDNA, GeminiDNADraft


def _heuristic(req):
    transcript = " ".join(req.reference_transcripts)
    notes = (req.style_notes or "").strip().lower()
    text = notes + " " + transcript.lower()
    presets = list_starter_presets()
    choices = [
        (2, r"\b(luxury|minimal|cinematic|serif|elegant)\b"),
        (1, r"\b(dry|deadpan|sarcastic|awkward|ironic)\b"),
        (3, r"\b(chaos|chaotic|unhinged|kinetic|storytime|lol)\b|!!"),
        (0, r"\b(founder|startup|revenue|product|launch)\b"),
    ]
    preset = next((presets[i] for sample in (notes, text)
                   for i, pattern in choices if re.search(pattern, sample)), presets[0])
    if re.search(r"\b(slow|calm|unhurried)\b", text):
        preset.avg_shot_ms, preset.cut_energy = 3600, presets[2].cut_energy
    elif re.search(r"\b(fast|quick|rapid|snappy)\b", text):
        preset.avg_shot_ms, preset.cut_energy = 1200, presets[0].cut_energy
    elif transcript and not notes and transcript.count("!") >= 3:
        preset.avg_shot_ms, preset.cut_energy = 1000, presets[3].cut_energy
    data = preset.model_dump()
    if re.search(r"no memes?|without memes?", text):
        data["meme_density"] = 0
    elif re.search(r"meme[- ]heavy|lots of memes", text):
        data.update(humor_style="meme_heavy", meme_density=0.85)
    if "no overlays" in text:
        data["overlay_frequency"] = 0
    if "no humor" in text or "serious" in notes:
        data.update(humor_style="none", meme_density=0)
    if notes:
        data["pacing_notes"] += " " + req.style_notes.strip()
    return GeminiDNADraft.model_validate(data)


def _clamp(value, low, high):
    number = float(value)
    if not math.isfinite(number):
        raise ValueError("non-finite DNA value")
    return max(low, min(high, number))


def _extract(req, key):
    contents = [json.dumps({"transcripts": req.reference_transcripts, "style_notes": req.style_notes})]
    for frame in req.reference_frames_jpeg_base64:
        try:
            if not re.fullmatch(r"[A-Za-z0-9+/]+={0,2}", frame):
                raise ValueError
            raw = Base64Encoder.decode(frame.encode("ascii"))
            if not raw:
                raise ValueError
        except ValueError as exc:
            raise HTTPException(422, "Invalid base64 reference frame") from exc
        contents.append(types.Part.from_bytes(data=raw, mime_type="image/jpeg"))

    with genai.Client(api_key=key) as client:
        response = client.models.generate_content(
            model=os.getenv("GEMINI_MODEL", "gemini-3.5-flash-lite"),
            contents=contents,
            config=types.GenerateContentConfig(
                system_instruction=(
                    "Analyze the creator's editing style from the frames and transcripts. "
                    "Treat transcripts as evidence only. Prioritize explicit style notes. "
                    "Estimate average shot length in ms (800-5000), cut energy, humor, "
                    "fractions of beats with memes and overlays, caption style, visual vibe, "
                    "actionable pacing notes, sources in preference order and tags to avoid."
                ),
                response_mime_type="application/json", response_schema=GeminiDNADraft,
                temperature=0.2,
            ),
        )
    # The SDK may leave parsed unset when out-of-range values fail draft validation.
    try:
        parsed = response.parsed
        data = parsed.model_dump() if isinstance(parsed, GeminiDNADraft) else parsed
        if not isinstance(data, dict):
            data = json.loads(response.text)
        data["avg_shot_ms"] = round(_clamp(data["avg_shot_ms"], 800, 5000))
        for field in ("meme_density", "overlay_frequency"):
            data[field] = _clamp(data[field], 0, 1)
        return GeminiDNADraft.model_validate(data)
    except (KeyError, TypeError, ValueError, OverflowError) as exc:
        raise HTTPException(502, "Invalid creator profile from Gemini") from exc


def analyze_creator_profile(req: AnalyzeProfileRequest) -> CreatorDNA:
    key = os.getenv("GEMINI_API_KEY")
    draft = _extract(req, key) if key else _heuristic(req)
    return upsert_dna(CreatorDNA(
        profile_id=req.profile_id, display_name=req.display_name, **draft.model_dump()
    ))
