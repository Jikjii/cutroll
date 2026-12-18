"""Shared wire models for the v1 EDL and v2 director contracts."""

from enum import Enum
from typing import Annotated, Literal, Optional

from pydantic import AfterValidator, BaseModel, Field, WithJsonSchema, model_validator


# These v1 types retain their camelCase keys even when nested inside v2.
class WordToken(BaseModel):
    id: int
    text: str
    startMs: int
    endMs: int


class EDLRequest(BaseModel):
    words: list[WordToken]
    targetSec: int = Field(ge=5, le=180)
    mode: Literal["talking_broll", "voiceover_broll"]


class EDLClause(BaseModel):
    id: int
    text: str
    startMs: int
    endMs: int
    priority: int = Field(ge=1, le=10)
    role: Literal["hook", "body", "cta"]
    isRetake: bool
    visualQuery: Optional[str] = None


class EDLResponse(BaseModel):
    clauses: list[EDLClause]


class OutputFormat(str, Enum):
    video = "video"
    carousel = "carousel"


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
    talking_head = "talking_head"


class BeatLayout(str, Enum):
    fullscreen = "fullscreen"
    top_overlay = "top_overlay"
    split_screen = "split_screen"
    pip_corner = "pip_corner"


class CameraMotion(str, Enum):
    none = "none"
    punch_in = "punch_in"
    slow_zoom_in = "slow_zoom_in"
    slow_zoom_out = "slow_zoom_out"
    pan_lr = "pan_lr"


class OverlayType(str, Enum):
    none = "none"
    meme_popup = "meme_popup"
    callout_card = "callout_card"
    headline_card = "headline_card"
    stat_badge = "stat_badge"
    sticker = "sticker"


class OverlayPosition(str, Enum):
    top = "top"
    center = "center"
    bottom = "bottom"
    floating = "floating"


class SfxCue(str, Enum):
    none = "none"
    whoosh = "whoosh"
    pop = "pop"
    riser = "riser"
    vine_boom = "vine_boom"
    camera_shutter = "camera_shutter"
    chime = "chime"


class FeedbackEventType(str, Enum):
    exported = "exported"
    swapped_beat = "swapped_beat"
    deleted_overlay = "deleted_overlay"
    rejected_meme = "rejected_meme"
    changed_caption_style = "changed_caption_style"
    changed_template = "changed_template"


class ZeitgeistKind(str, Enum):
    meme_clip = "meme_clip"
    sound_trope = "sound_trope"
    template_trend = "template_trend"
    reaction_gif = "reaction_gif"


class CreatorDNA(BaseModel):
    profile_id: str
    display_name: str
    avg_shot_ms: int
    cut_energy: CutEnergy
    humor_style: HumorStyle
    meme_density: float
    overlay_frequency: float
    caption_style: CaptionStyle
    visual_vibe: str
    pacing_notes: str
    preferred_sources: list[BeatSource]
    avoid_tags: list[str]
    version: int = 1


class AnalyzeProfileRequest(BaseModel):
    profile_id: str
    display_name: str
    reference_frames_jpeg_base64: list[str]
    reference_transcripts: list[str]
    style_notes: str | None = None


class AnalyzeProfileResponse(BaseModel):
    dna: CreatorDNA


class ProfileFeedbackRequest(BaseModel):
    profile_id: str
    event_type: FeedbackEventType
    current_dna: CreatorDNA | None = None
    beat_id: int | None = None
    source: BeatSource | None = None
    overlay_type: OverlayType | None = None
    meme_id: str | None = None
    template_id: str | None = None
    caption_style: CaptionStyle | None = None
    notes: str | None = None


class ProfileFeedbackResponse(BaseModel):
    dna: CreatorDNA
    applied_delta_summary: str


class TemplateSlotSpec(BaseModel):
    slot_index: int
    role: str
    layout: BeatLayout
    min_ms: int
    max_ms: int
    suggested_overlay: OverlayType
    suggested_motion: CameraMotion


class TemplateBlueprint(BaseModel):
    template_id: str
    name: str
    format: OutputFormat
    category: str
    description: str
    target_aspect: Literal["9:16", "4:5"]
    hook_window_ms: int
    default_beat_ms: int
    recommended_dna_tags: list[str]
    slots: list[TemplateSlotSpec]


class TemplatesListResponse(BaseModel):
    templates: list[TemplateBlueprint]


class ZeitgeistItem(BaseModel):
    item_id: str
    kind: ZeitgeistKind
    title: str
    tags: list[str]
    humor_styles: list[HumorStyle]
    asset_url: str
    preview_url: str | None = None
    duration_ms: int
    freshness_score: float


class CandidateClipInput(BaseModel):
    local_identifier: str
    duration_ms: int
    aspect_ratio: float
    clip_score: float
    strip_jpeg_base64: str
    keyframe_times_ms: list[int]
    has_location: bool
    created_at: float


class DirectRequest(BaseModel):
    words: list[WordToken]
    mode: str
    output_format: OutputFormat = OutputFormat.video
    target_duration_s: int | None = None
    template_id: str | None = None
    creator_dna: CreatorDNA | None = None
    reference_face_jpeg_base64: str | None = None
    candidates: list[CandidateClipInput] = Field(default_factory=list)
    allow_ai_generation: bool = True
    max_ai_clips: int = 3


class BeatOverlay(BaseModel):
    type: OverlayType
    text: str | None = None
    subtext: str | None = None
    asset_url: str | None = None
    meme_id: str | None = None
    position: OverlayPosition = OverlayPosition.top
    start_offset_ms: int = 0
    duration_ms: int = 1200


class EDLBeat(BaseModel):
    cleaned_text: str | None = None
    id: int
    clause_id: int
    start_ms: int
    end_ms: int
    source: BeatSource
    layout: BeatLayout
    motion: CameraMotion
    sfx: SfxCue
    asset_local_identifier: str | None = None
    remote_asset_url: str | None = None
    clip_start_ms: int = 0
    visual_prompt: str
    fallback_query: str | None = None
    overlay: BeatOverlay | None = None
    confidence: float
    rationale: str | None = None


class CarouselSlide(BaseModel):
    index: int
    headline: str
    body: str
    source: BeatSource
    asset_local_identifier: str | None = None
    remote_asset_url: str | None = None
    visual_prompt: str
    overlay_style: str
    accent_color_hex: str | None = None


class FulfillmentSummary(BaseModel):
    camera_roll_count: int
    ai_video_count: int
    stock_count: int
    meme_count: int
    card_count: int
    estimated_cost_usd: float


class DirectResponse(BaseModel):
    version: str = "2.0"
    output_format: OutputFormat
    template_id: str | None = None
    clauses: list[EDLClause]
    beats: list[EDLBeat]
    carousel_slides: list[CarouselSlide] = Field(default_factory=list)
    applied_dna_version: int | None = None
    fulfillment_summary: FulfillmentSummary


# Gemini uses nullable scalars instead of JSON Schema unions. Keep numeric
# bounds in validators so they don't leak into response_schema.
def _check_fraction(value: float) -> float:
    if not 0 <= value <= 1:
        raise ValueError("expected a value between 0 and 1")
    return value


def _check_nonnegative(value: int) -> int:
    if value < 0:
        raise ValueError("expected a nonnegative index or timestamp")
    return value


def _check_positive(value: int) -> int:
    if value <= 0:
        raise ValueError("expected a positive duration")
    return value


_Fraction = Annotated[
    float, Field(description="From 0 to 1 inclusive."), AfterValidator(_check_fraction)
]
_Nonnegative = Annotated[int, AfterValidator(_check_nonnegative)]
_PositiveMs = Annotated[
    int, Field(description="Positive duration in ms."), AfterValidator(_check_positive)
]
_OptionalText = Annotated[str | None, WithJsonSchema({"type": "string", "nullable": True})]
_CandidateIndex = Annotated[
    _Nonnegative | None,
    WithJsonSchema({"type": "integer", "nullable": True}),
    Field(description="Zero-based candidate index for camera roll footage, otherwise null."),
]


class GeminiBeatDecision(BaseModel):
    cleaned_text: _OptionalText = None
    visual_confidence: _Fraction = 0.0
    fallback_source: BeatSource = BeatSource.stock_video
    clause_id: int
    start_ms: _Nonnegative = Field(description="Inclusive transcript time in ms, at least 0.")
    end_ms: _Nonnegative = Field(description="Exclusive transcript time after start_ms.")
    source: BeatSource
    candidate_index: _CandidateIndex = None
    clip_start_ms: _Nonnegative = Field(description="Nonnegative offset in the selected clip.")
    layout: BeatLayout
    motion: CameraMotion
    sfx: SfxCue
    visual_prompt: str
    fallback_query: _OptionalText = None
    overlay_type: OverlayType
    overlay_text: _OptionalText = None
    overlay_subtext: _OptionalText = None
    overlay_position: OverlayPosition = OverlayPosition.top
    overlay_start_ms: _Nonnegative = Field(default=0, description="Offset from beat start, at least 0.")
    overlay_duration_ms: _PositiveMs = 1200
    meme_id: _OptionalText = None
    confidence: _Fraction
    rationale: _OptionalText = None

    @model_validator(mode="after")
    def check_timing(self):
        if self.end_ms <= self.start_ms:
            raise ValueError("end_ms must follow start_ms")
        return self


class GeminiSlideDecision(BaseModel):
    index: _Nonnegative = Field(description="Zero-based slide index.")
    headline: str
    body: str
    source: BeatSource
    candidate_index: _CandidateIndex = None
    visual_prompt: str
    overlay_style: str
    accent_color_hex: _OptionalText = None


class GeminiDirectorPlan(BaseModel):
    dropped_word_start_indices: list[_Nonnegative] = Field(default_factory=list)
    dropped_word_end_indices: list[_Nonnegative] = Field(default_factory=list)
    beats: list[GeminiBeatDecision] = Field(description="Ordered video decisions, empty for a carousel.")
    carousel_slides: list[GeminiSlideDecision] = Field(
        description="Ordered carousel decisions, empty for video."
    )


    @model_validator(mode="after")
    def check_drops(self):
        starts, ends = self.dropped_word_start_indices, self.dropped_word_end_indices
        if len(starts) != len(ends) or any(a > b for a, b in zip(starts, ends)):
            raise ValueError("Expected paired, inclusive dropped word ranges")
        return self


class GeminiDNADraft(BaseModel):
    """Style observations only. The service owns profile identity and version."""

    avg_shot_ms: _PositiveMs
    cut_energy: CutEnergy
    humor_style: HumorStyle
    meme_density: _Fraction
    overlay_frequency: _Fraction
    caption_style: CaptionStyle
    visual_vibe: str
    pacing_notes: str
    preferred_sources: list[BeatSource]
    avoid_tags: list[str]
