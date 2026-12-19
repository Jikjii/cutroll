"""Shared Track A models. Profile identity is separate from the selected preset."""

from enum import Enum
from typing import Annotated, Literal

from pydantic import BaseModel, Field, model_validator


class CutEnergy(str, Enum):
    calm = "calm"
    balanced = "balanced"
    fast = "fast"
    hyper = "hyper"


class HumorStyle(str, Enum):
    none = "none"
    dry_deadpan = "dry_deadpan"
    chaotic_storytime = "chaotic_storytime"
    founder_direct = "founder_direct"
    luxury_minimal = "luxury_minimal"
    meme_heavy = "meme_heavy"


class CaptionStyle(str, Enum):
    clean_bold = "clean_bold"
    editorial_serif = "editorial_serif"
    kinetic_pop = "kinetic_pop"
    minimal_sub = "minimal_sub"
    custom = "custom"


class BeatSource(str, Enum):
    camera_roll = "camera_roll"
    ai_video = "ai_video"
    stock_video = "stock_video"
    meme_clip = "meme_clip"
    text_card = "text_card"
    backdrop = "backdrop"
    talking_head = "talking_head"


Fraction = Annotated[float, Field(ge=0, le=1)]


class CreatorFormat(BaseModel):
    id: str = Field(min_length=1, max_length=64)
    title: str = Field(min_length=1, max_length=48)
    vibe_tag: str = Field(min_length=1, max_length=40)
    thumbnail_url: str | None = None
    hook_cut_cadence_sec: float | None = Field(default=None, ge=0.5, le=30)
    target_cut_cadence_sec: float | None = Field(default=None, ge=0.5, le=30)
    meme_density: Fraction | None = None


class SignatureIntro(BaseModel):
    enabled: bool = True
    type: Literal["rapid_montage", "cold_open", "none"] = "none"
    label: str = Field(default="", max_length=90)
    title_text: str = Field(default="", max_length=48)
    clip_count: int = Field(default=8, ge=6, le=10)
    clip_duration_ms: int = Field(default=550, ge=450, le=700)

    @model_validator(mode="after")
    def defaults(self):
        if self.type == "none":
            self.enabled = False
        elif not self.label:
            self.label = ("Cold-open teaser" if self.type == "cold_open"
                          else f"{self.clip_count}-clip rapid montage + typed title")
        return self


class CreatorDNA(BaseModel):
    avatar_url: str | None = None
    formats: list[CreatorFormat] = Field(default_factory=list, max_length=4)
    selected_format_id: str | None = None
    signature_intro: SignatureIntro = Field(default_factory=SignatureIntro)

    id: str = "default"
    name: str = "Talking Head"
    max_pause_ms: int = Field(default=150, ge=0)
    target_cut_cadence_sec: float = Field(default=2.4, ge=0.5, le=30)
    hook_cut_cadence_sec: float = Field(default=2, ge=0.5, le=30)
    zoom_scale: float = Field(default=1.12, ge=1.1, le=1.15)
    zoom_frequency: Fraction = 0.5
    meme_density: Fraction = 0.2
    broll_confidence_threshold: Fraction = 0.75
    allow_ai_video: bool = False
    allow_text_cards: bool = False
    seamless_loop: bool = True

    # Existing profile analysis, feedback and saved presets.
    profile_id: str = "default"
    display_name: str = "Talking Head"
    avg_shot_ms: int = 2400
    cut_energy: CutEnergy = CutEnergy.fast
    humor_style: HumorStyle = HumorStyle.none
    overlay_frequency: Fraction = 0.2
    caption_style: CaptionStyle = CaptionStyle.clean_bold
    visual_vibe: str = ""
    pacing_notes: str = ""
    preferred_sources: list[BeatSource] = Field(default_factory=list)
    avoid_tags: list[str] = Field(default_factory=list)
    version: int = 1

    @model_validator(mode="after")
    def select_format(self):
        ids = [item.id for item in self.formats]
        if len(set(ids)) != len(ids):
            raise ValueError("Format IDs must be unique")
        if self.selected_format_id not in ids:
            self.selected_format_id = ids[0] if ids else None
        return self

    @model_validator(mode="before")
    @classmethod
    def migrate_profile(cls, data):
        if not isinstance(data, dict):
            return data
        values = data.copy()
        for key, legacy in (("id", "profile_id"), ("name", "display_name")):
            if legacy in values:
                values.setdefault(key, values[legacy])
            elif key in values:
                values[legacy] = values[key]
        return values


def retention_presets() -> list[CreatorDNA]:
    return [
        CreatorDNA(
            id="tiktok_shop_ugc", name="TikTok Shop / UGC", max_pause_ms=140,
            target_cut_cadence_sec=2.2, hook_cut_cadence_sec=1.8, avg_shot_ms=2200,
            zoom_scale=1.10, zoom_frequency=0.35, meme_density=0.05,
            broll_confidence_threshold=0.7, humor_style="founder_direct",
            preferred_sources=["camera_roll", "talking_head"],
            visual_vibe="Prioritize product close-ups and demos from Camera Roll.",
        ),
        CreatorDNA(
            id="commentary_rant", name="Commentary / Rant", max_pause_ms=120,
            target_cut_cadence_sec=1.9, hook_cut_cadence_sec=1.5, avg_shot_ms=1900,
            zoom_scale=1.15, zoom_frequency=0.9, meme_density=0.65,
            broll_confidence_threshold=0.85, humor_style="meme_heavy", cut_energy="hyper",
            preferred_sources=["talking_head", "meme_clip", "camera_roll"],
            visual_vibe="Punch in on emphasis and use KLIPY reactions on punchlines.",
        ),
    ]


class EyeAnchor(BaseModel):
    x: Fraction
    y: Fraction


class VisualDeadZone(BaseModel):
    start_ms: int = Field(ge=0)
    end_ms: int = Field(gt=0)

    @model_validator(mode="after")
    def ordered(self):
        if self.end_ms <= self.start_ms:
            raise ValueError("Empty visual interval")
        return self


class RetentionSignals(BaseModel):
    eye_anchor: EyeAnchor | None = None
    # Mono linear RMS, one value per 250 ms starting at source time zero.
    energy_windows: list[Fraction] = Field(default_factory=list)
    visual_dead_zones: list[VisualDeadZone] = Field(default_factory=list)


class RetentionReport(BaseModel):
    hook_latency_ms: int
    dead_zones_fixed: int
    avg_cut_cadence_sec: float
    loop_tightness_ms: int
    predicted_hold_score: int = Field(ge=0, le=100)
    warnings: list[str]
