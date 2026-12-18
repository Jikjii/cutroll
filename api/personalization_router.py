from fastapi import APIRouter, HTTPException, Query

if __package__:
    from . import schemas
    from .dna.analyzer import analyze_creator_profile
    from .dna.feedback import apply_feedback
    from .dna.store import get_dna, list_starter_presets, upsert_dna
    from .templates.registry import list_templates
    from .zeitgeist.index import initialize, ingest_zeitgeist_items, search_zeitgeist
else:  # Render starts uvicorn main:app in api/.
    import schemas
    from dna.analyzer import analyze_creator_profile
    from dna.feedback import apply_feedback
    from dna.store import get_dna, list_starter_presets, upsert_dna
    from templates.registry import list_templates
    from zeitgeist.index import initialize, ingest_zeitgeist_items, search_zeitgeist


router = APIRouter(on_startup=[initialize])


@router.post("/v2/profile/analyze")
def analyze(req: schemas.AnalyzeProfileRequest) -> schemas.AnalyzeProfileResponse:
    return schemas.AnalyzeProfileResponse(dna=analyze_creator_profile(req))


@router.get("/v2/profile/presets")
def presets() -> list[schemas.CreatorDNA]:
    return list_starter_presets()


@router.get("/v2/profile/{profile_id}")
def profile(profile_id: str) -> schemas.CreatorDNA:
    dna = get_dna(profile_id)
    if dna is None:
        raise HTTPException(404, "Creator profile not found")
    return dna


@router.put("/v2/profile/{profile_id}")
def save_profile(profile_id: str, dna: schemas.CreatorDNA) -> schemas.CreatorDNA:
    if profile_id != dna.profile_id:
        raise HTTPException(400, "Profile ID must match the request body")
    return upsert_dna(dna)


@router.post("/v2/profile/feedback")
def feedback(req: schemas.ProfileFeedbackRequest) -> schemas.ProfileFeedbackResponse:
    return apply_feedback(req)


@router.get("/v2/templates")
def templates(output_format: schemas.OutputFormat | None = Query(None, alias="format")) -> schemas.TemplatesListResponse:
    return schemas.TemplatesListResponse(templates=list_templates(output_format))


@router.get("/v2/zeitgeist/search")
def search(q: str, humor_style: schemas.HumorStyle | None = None,
           avoid_tags: list[str] | None = Query(None), limit: int = Query(5, ge=1)) -> list[schemas.ZeitgeistItem]:
    tags = [tag for group in avoid_tags or [] for tag in group.split(",")]
    return search_zeitgeist(q, humor_style, tags, limit)


@router.post("/v2/zeitgeist/ingest")
def ingest(items: list[schemas.ZeitgeistItem]) -> dict[str, int]:
    return {"ingested": ingest_zeitgeist_items(items)}
